#!/usr/bin/env python3
"""Protected approval/Apply adapter; workflow AWS jobs remain disabled.

Inputs/receipts come only from the reviewed workflow's needs/steps, never dispatch
JSON. GitHub API evidence authenticates that workflow, its review and its jobs.
Terraform/providers/modules are trusted privileged code, not sandboxed by Python.
"""

import argparse
import base64
from copy import deepcopy
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import quote

import application_release_plan as plan
import release_coordinator as rc
import release_manifest as rm

JOB_NAMES = {"plan": "Plan and publish candidate", "approval": "Approve saved application plan",
             "admit": "Admit approved application release", "apply": "Apply approved saved plan",
             "outcome": "Record application release outcome"}


def require_stage(execution, stage):
    rm.require(execution["run_attempt"] == 1, "FRESH_DISPATCH_REQUIRED")
    rm.require(execution["job"] == stage, "WRONG_WORKFLOW_JOB")


def executor(execution):
    return {**{k: execution[k] for k in ("repository", "workflow_ref", "workflow_sha", "run_id", "run_attempt")},
            "job": "apply"}


def github_state(execution, token, fetch=plan.github_request):
    rm.require(execution["run_attempt"] == 1, "FRESH_DISPATCH_REQUIRED")
    prefix = f"repos/{execution['repository']}/actions/runs/{execution['run_id']}"
    run = rm.json_bytes(fetch(prefix, token))
    path = execution["workflow_ref"].removeprefix(execution["repository"] + "/").split("@", 1)[0]
    rm.require(str(run["id"]) == execution["run_id"] and run["run_attempt"] == 1
               and run["event"] == "workflow_dispatch" and run["head_sha"] == execution["commit_sha"]
               and run["head_branch"] == execution["ref"].removeprefix("refs/heads/")
               and run["path"] == path and run["repository"]["full_name"] == execution["repository"]
               and run["head_repository"]["full_name"] == execution["repository"]
               and run["actor"]["login"] == execution["actor"]
               and run["triggering_actor"]["login"] == execution["triggering_actor"], "GITHUB_EXECUTION_CHANGED")
    listing = rm.json_bytes(fetch(prefix + "/attempts/1/jobs?per_page=100", token))
    # The fixed, non-matrix workflow fits one page; never verify an incomplete list.
    rm.require(listing["total_count"] == len(listing["jobs"]) <= 100, "INCOMPLETE_JOB_EVIDENCE")
    return listing["jobs"]


def observed_job(jobs, execution, stage, completed=False, *, job_names=JOB_NAMES):
    matches = [job for job in jobs if job["name"] == job_names[stage]]
    rm.require(len(matches) == 1, "AMBIGUOUS_JOB_EVIDENCE")
    job = matches[0]
    rm.require(str(job["run_id"]) == execution["run_id"] and job["head_sha"] == execution["commit_sha"]
               and rc.integer(job["id"], 1), "JOB_EXECUTION_CHANGED")
    if completed:
        rm.require(job["status"] == "completed" and job["conclusion"] == "success", "UPSTREAM_JOB_NOT_SUCCESSFUL")
    return job


def candidate(selected, source, execution, value):
    rm.require(execution["run_attempt"] == 1, "FRESH_DISPATCH_REQUIRED")
    rm.fields(value, "schema_version status execution_allowed target_id source_revision executor bundle manifest", "INVALID_CANDIDATE")
    rm.require(type(value["schema_version"]) is int and value["schema_version"] == 1
               and value["status"] == "CANDIDATE" and value["execution_allowed"] is False
               and value["target_id"] == selected["resolved"]["id"]
               and value["source_revision"] == source["revision"] and value["executor"] == executor(execution), "CANDIDATE_CHANGED")
    artifacts = selected["resolved"]["configuration"]["artifacts"]
    prefix = f"{artifacts['key_prefix']}{execution['run_id']}/1/"
    for kind, filename in (("bundle", "plan.zip"), ("manifest", "manifest.json")):
        value_fields = "bucket key version_id" + (" sha256" if kind == "manifest" else "")
        rm.fields(value[kind], value_fields, "INVALID_OBJECT_REFERENCE")
        rm.require(value[kind]["bucket"] == artifacts["bucket"] and value[kind]["key"] == prefix + filename
                   and rc.text(value[kind]["version_id"]) and value[kind]["version_id"] != "null", "OBJECT_REFERENCE_CHANGED")
    rm.require(rc.is_digest(value["manifest"]["sha256"]), "INVALID_MANIFEST_DIGEST")


def approval_snapshot(selected, source, execution, handoff, token, snapshot=None, fetch=plan.github_request, *, job_names=JOB_NAMES):
    candidate(selected, source, execution, handoff)
    jobs = github_state(execution, token, fetch)
    observed_job(jobs, execution, "plan", completed=True, job_names=job_names)
    job = observed_job(jobs, execution, "approval", completed=execution["job"] != "approval", job_names=job_names)
    target = selected["resolved"]["configuration"]
    prefix = f"repos/{execution['repository']}"
    environment = rm.json_bytes(fetch(prefix + "/environments/" + quote(target["execution"]["apply_environment"], safe=""), token))
    rules = [r for r in environment["protection_rules"] if r["type"] == "required_reviewers"]
    branches = environment.get("deployment_branch_policy") or {}
    rm.require(environment["name"] == target["execution"]["apply_environment"] and rc.integer(environment["id"], 1)
               and environment.get("can_admins_bypass") is False and len(rules) == 1 and rules[0].get("reviewers")
               and (branches.get("protected_branches") is True or branches.get("custom_branch_policies") is True),
               "UNPROTECTED_APPROVAL_ENVIRONMENT")
    reviews = rm.json_bytes(fetch(prefix + f"/actions/runs/{execution['run_id']}/approvals", token))
    relevant = [r for r in reviews if any(e["id"] == environment["id"] and e["name"] == environment["name"]
                                         for e in r["environments"])]
    rm.require(relevant and all(r["state"] == "approved" for r in relevant), "ENVIRONMENT_APPROVAL_REQUIRED")
    reviewers = [{"id": r["user"]["id"], "login": r["user"]["login"]} for r in relevant
                 if r["user"]["type"] == "User" and rc.integer(r["user"]["id"], 1)]
    rm.require(reviewers, "HUMAN_REVIEW_REQUIRED")
    reviewer = snapshot["reviewer"] if snapshot is not None else sorted(reviewers, key=lambda r: r["id"])[0]
    rm.require(reviewer in reviewers, "APPROVAL_REVIEWER_CHANGED")
    if rules[0].get("prevent_self_review") is True:
        rm.require(reviewer["login"] != execution["actor"], "SELF_REVIEW_PROHIBITED")
    value = {"schema_version": 1, "target_id": handoff["target_id"], "manifest_sha256": handoff["manifest"]["sha256"],
             "executor": executor(execution), "environment": {k: environment[k] for k in ("id", "name")},
             "reviewer": reviewer, "approval_job_id": job["id"]}
    if snapshot is not None:
        rm.require(rc.canonical(snapshot) == rc.canonical(value), "APPROVAL_SNAPSHOT_CHANGED")
    return value


def evidence_reference(execution, kind, packet, artifact_id, token, fetch=plan.github_request, *, artifact_prefix="application"):
    rm.require(str(artifact_id).isdigit() and int(artifact_id) > 0, "EVIDENCE_ARTIFACT_REQUIRED")
    path = f"repos/{execution['repository']}/actions/artifacts/{artifact_id}"
    artifact = rm.json_bytes(fetch(path, token))
    rm.require(str(artifact["id"]) == str(artifact_id) and artifact["expired"] is False
               and artifact["name"] == f"{artifact_prefix}-{kind}-{execution['run_id']}-1"
               and str(artifact["workflow_run"]["id"]) == execution["run_id"]
               and artifact["workflow_run"]["head_sha"] == execution["commit_sha"], "EVIDENCE_PROVENANCE_CHANGED")
    # The protected writer uploads this exact canonical JSON; the API associates
    # the artifact with a run, not a job or the JSON's content digest. The fixed
    # workflow's direct step output binds its artifact ID to this writer/packet.
    return {"uri": f"https://api.github.com/{path}", "sha256": rc.digest(packet)}


def verified_approval(selected, source, execution, handoff, approval, token, fetch=plan.github_request):
    snapshot = approval_snapshot(selected, source, execution, handoff, token, approval["snapshot"], fetch)
    reference = evidence_reference(execution, "approval", snapshot, approval["artifact_id"], token, fetch)
    rm.require(reference == approval["reference"], "APPROVAL_REFERENCE_CHANGED")
    return rm.VerifiedApproval(reference, snapshot["manifest_sha256"], snapshot["executor"])


def source_files(selected, source, token, fetch=plan.github_request):
    target = selected["resolved"]["configuration"]
    rm.require(source["repository"] == target["source"]["repository"] and source["root"] == target["source"]["root"]
               and source["ref"] in target["source"]["allowed_refs"] and rc.is_digest(source["revision"], 40), "SOURCE_NOT_ADMITTED")
    prefix = f"repos/{source['repository']}/git/"
    commit = rm.json_bytes(fetch(prefix + "commits/" + source["revision"], token))
    rm.require(commit["sha"] == source["revision"], "SOURCE_COMMIT_CHANGED")
    tree_sha = commit["tree"]["sha"]
    def tree(sha):
        value = rm.json_bytes(fetch(prefix + "trees/" + sha, token))
        rm.require(value["sha"] == sha and value.get("truncated") is False, "INCOMPLETE_SOURCE_TREE")
        return {entry["path"]: entry for entry in value["tree"]}
    for part in Path(source["root"]).parts:
        entry = tree(tree_sha)[part]
        rm.require(entry["type"] == "tree" and entry["mode"] == "040000", "SOURCE_DIRECTORY_REQUIRED")
        tree_sha = entry["sha"]
    entries = tree(tree_sha)
    rm.require(not any(name in {"terraform.tfvars", "terraform.tfvars.json"}
                       or name.endswith((".auto.tfvars", ".auto.tfvars.json", ".tfstate", ".tfstate.backup"))
                       for name in entries), "AMBIENT_ROOT_INPUTS")
    result = {}
    for name in (plan.INPUT_SOURCE, rm.LOCK_FILE):
        entry = entries[name]
        rm.require(entry["type"] == "blob" and entry["mode"] in {"100644", "100755"}, "REGULAR_SOURCE_FILE_REQUIRED")
        blob = rm.json_bytes(fetch(prefix + "blobs/" + entry["sha"], token))
        rm.require(blob["sha"] == entry["sha"] and blob["encoding"] == "base64", "SOURCE_BLOB_CHANGED")
        result[name] = base64.b64decode(blob["content"])
        rm.require(len(result[name]) == blob["size"], "SOURCE_BLOB_CHANGED")
    return result


def prepare_context(selected, source, status, execution, token, fetch=plan.github_request):
    require_stage(execution, "admit")
    files = source_files(selected, source, token, fetch)
    return rm.prepare_plan(selected["resolved"], source=source, execution=dict(execution, job="plan"),
                           coordinator_status=status, application_inputs=files[plan.INPUT_SOURCE], lockfile=files[rm.LOCK_FILE],
                           terraform_version=selected["resolved"]["configuration"]["terraform_version"])


def download(s3, reference, artifacts):
    response = s3.get_object(Bucket=reference["bucket"], Key=reference["key"], VersionId=reference["version_id"],
                             ChecksumMode="ENABLED")
    stream = response["Body"]
    try:
        body = stream.read(rm.MAX_BUNDLE_BYTES + 1)
    finally:
        stream.close()
    rm.require(len(body) <= rm.MAX_BUNDLE_BYTES and len(body) == response["ContentLength"]
               and response["VersionId"] == reference["version_id"]
               and response.get("ServerSideEncryption") == "aws:kms" and response.get("BucketKeyEnabled") is True
               and response.get("SSEKMSKeyId") == artifacts["kms_key_id"]
               and response.get("ChecksumSHA256") == base64.b64encode(bytes.fromhex(rm.sha256(body))).decode(),
               "DOWNLOADED_OBJECT_CHANGED")
    return body


def verify_candidate(prepared, handoff, approval, execution, s3):
    artifacts = prepared["resolved"]["configuration"]["artifacts"]
    manifest = download(s3, handoff["manifest"], artifacts)
    rm.require(rm.sha256(manifest) == handoff["manifest"]["sha256"], "MANIFEST_DIGEST_CHANGED")
    bundle = download(s3, handoff["bundle"], artifacts)
    verified = rm.verify_release(manifest, prepared=prepared, approval=approval, executor=executor(execution),
                                 bundle=bundle, downloaded_object=handoff["bundle"])
    return verified, manifest, bundle


def admit(prepared, verified, execution, store, publication_reader, *, job_reader=None):
    require_stage(execution, "admit")
    binding = verified["binding"]
    target = prepared["resolved"]["configuration"]
    context = rc.TrustedContext(rm.scope(target), target["coordination"]["parameter_name"],
                               frozenset({"reserve", "claim-execution"}), binding)
    controller = rc.Coordinator(store, context, publication_reader, job_reader=job_reader)
    reserved = controller.execute("reserve", binding=binding)
    rm.require(reserved["status"] == "COMMITTED", "RESERVATION_NOT_ACKNOWLEDGED")
    claim = controller.execute("claim-execution", binding=binding)
    rm.require(claim["status"] == "EXECUTION_GRANTED" and claim["execution_allowed"] is True,
               "FRESH_EXECUTION_CLAIM_REQUIRED")
    return {"schema_version": 1, "manifest_sha256": verified["manifest_sha256"], "binding": binding, "claim": claim}


def check_grant(grant, execution, verified=None, *, kind="application"):
    rm.require(execution["run_attempt"] == 1, "FRESH_DISPATCH_REQUIRED")
    binding, claim = grant["binding"], grant["claim"]
    rm.require(type(grant["schema_version"]) is int and grant["schema_version"] == 1
               and binding["schema_version"] == 2 and "jobs" in binding
               and binding["executor"] == executor(execution) and binding["kind"] == kind and binding["mode"] == "apply"
               and claim["command"] == "claim-execution" and claim["status"] == "EXECUTION_GRANTED"
               and claim["execution_allowed"] is True and claim["state"] == "EXECUTION_CLAIMED"
               and claim["operation_id"] == rc.operation_id(binding) and claim["binding_sha256"] == rc.digest(binding)
               and rc.text(claim["execution_claim_id"]), "INVALID_EXECUTION_GRANT")
    if verified is not None:
        rm.require(binding == verified["binding"] and grant["manifest_sha256"] == verified["manifest_sha256"], "GRANT_BINDING_CHANGED")


def disabled_resources(resources):
    for resource in resources:
        kind, value = resource["type"], resource["values"]
        # This checkpoint may provision disabled delivery infrastructure only.
        if kind == "aws_scheduler_schedule":
            rm.require(value.get("state") == "DISABLED", "SCHEDULE_DELIVERY_ENABLED")
        if kind == "aws_cloudwatch_event_rule":
            rm.require(value.get("state") == "DISABLED", "COMPLETION_DELIVERY_ENABLED")
        if kind == "aws_lambda_event_source_mapping":
            rm.require(value.get("enabled") is False, "QUEUE_DELIVERY_ENABLED")
        if kind == "aws_lambda_function":
            rm.require(value.get("reserved_concurrent_executions") == 0, "BROKER_RUNTIME_ENABLED")


def state_resources(module):
    result = list(module.get("resources", []))
    for child in module.get("child_modules", []):
        result.extend(state_resources(child))
    return result


def accept_state(document, prepared):
    values = document["values"]
    outputs = values["outputs"]
    target = prepared["resolved"]["configuration"]
    expected_prefix = f"{target['cloud_name']}-{target['environment']}-{target['application_id']}"
    rm.require(outputs["name_prefix"]["value"] == expected_prefix, "APPLICATION_IDENTITY_CHANGED")
    expected = deepcopy(prepared["inputs"]["expected_publication"])
    expected["terraform_value_sha256"] = expected.pop("value_sha256")
    publication = outputs["foundation_publication"]["value"]
    rm.require(all(publication[k] == v for k, v in expected.items()), "APPLIED_PUBLICATION_CHANGED")
    disabled_resources(state_resources(values["root_module"]))
    for schedule in outputs["scheduler"]["value"]["schedules"].values():
        rm.require(schedule["state"] == "DISABLED", "SCHEDULE_DELIVERY_ENABLED")


def result_packet(grant, execution, status="UNKNOWN", exit_code=None, acceptance="UNKNOWN"):
    return {"schema_version": 1, "operation_id": grant["claim"]["operation_id"],
            "binding_sha256": grant["claim"]["binding_sha256"], "execution_claim_id": grant["claim"]["execution_claim_id"],
            "executor": executor(execution), "execution_status": status, "terraform_exit_code": exit_code, "acceptance": acceptance}


def run_apply(selected, source, status, execution, checkout, work, grant, approval, handoff, env, run=subprocess.run):
    require_stage(execution, "apply")
    root, prepared = plan.prepare(selected, source, status, dict(execution, job="plan"), checkout)
    manifest = plan.regular_bytes(work / "manifest.json")
    bundle = plan.regular_bytes(work / "plan.zip")
    verified = rm.verify_release(manifest, prepared=prepared, approval=approval, executor=executor(execution),
                                 bundle=bundle, downloaded_object=handoff["bundle"])
    check_grant(grant, execution, verified)
    rm.require(not (root / ".terraform").exists(), "REUSED_TERRAFORM_DIRECTORY")
    (work / "tmp").mkdir(mode=0o700)
    plan.write_private(work / "terraform.rc", b'disable_checkpoint = true\n')
    plan.write_private(work / "backend.tfbackend.json", rc.canonical(prepared["backend"]))
    for name, content in rm._bundle(bundle).items():
        plan.write_private(work / name, content)
    child_env = plan.terraform_environment(env, work, selected["resolved"]["configuration"])
    broker_package = None
    if "broker_artifact" in selected["resolved"]["configuration"]:
        from broker_artifact import fetch_promoted
        target = selected["resolved"]["configuration"]
        clients = plan.aws_session(env, target["region"], target["execution"]["apply_role_arn"])
        broker_package = fetch_promoted(target, clients("s3"))
    exit_code = None
    execution_status, acceptance = "UNKNOWN", "UNKNOWN"
    with (work / "terraform.log").open("xb") as log:
        os.chmod(work / "terraform.log", 0o600)
        def command(args, output=log):
            return run(["terraform", f"-chdir={root}", *args], env=child_env, stdin=subprocess.DEVNULL,
                       stdout=output, stderr=log, check=True)
        def show(args, filename):
            with (work / filename).open("xb") as output:
                os.chmod(work / filename, 0o600)
                command(args, output)
            return rm.json_bytes(plan.regular_bytes(work / filename))
        try:
            command(["init", "-input=false", "-no-color", "-reconfigure", "-lockfile=readonly",
                     f"-backend-config={work / 'backend.tfbackend.json'}"])
            plan.verify_backend(root, prepared["backend"])
            version = show(["version", "-json"], "version.json")
            rm.require(version["terraform_version"] == prepared["toolchain"]["terraform_version"], "TOOLCHAIN_CHANGED")
            planned = show(["show", "-json", str(work / rm.PLAN_FILE)], "planned.json")
            disabled_resources(state_resources(planned["planned_values"]["root_module"]))
            if prepared['jobs']:
                from job_release import plan_inventory
                plan_inventory(planned, prepared, foundation=False)
            if broker_package is not None:
                from broker_artifact import check_deployment
                reviewed = dict(output_changes=planned.get("output_changes"),
                                resource_changes=planned.get("resource_changes", []),
                                resource_drift=planned.get("resource_drift", []))
                promotion = check_deployment(planned["planned_values"], prepared, broker_package, **reviewed)
                # This runner has neither a protected IAM mediator nor an independent
                # reader. A valid plan alone must never authorize a direct write.
                rm.require(promotion is None, "LAUNCHER_PROMOTION_REQUIRES_PROTECTED_EXECUTION")
            _, current = plan.prepare(selected, source, status, dict(execution, job="plan"), checkout)
            rm.require(rc.canonical(current) == rc.canonical(prepared), "APPLY_INPUTS_CHANGED")
            rm.require(plan.regular_bytes(work / rm.PLAN_FILE) == rm._bundle(bundle)[rm.PLAN_FILE], "SAVED_PLAN_CHANGED")
            try:
                command(["apply", "-input=false", "-no-color", str(work / rm.PLAN_FILE)])
                exit_code = 0
            except subprocess.CalledProcessError as error:
                exit_code = error.returncode
            execution_status = "COMPLETED"
            if exit_code == 0:
                acceptance = "FAILED"
                applied = show(["show", "-json"], "applied.json")
                accept_state(applied, prepared)
                if broker_package is not None:
                    check_deployment(applied["values"], prepared, broker_package, **reviewed, applied=True)
                acceptance = "PASSED"
        except Exception:
            # No retry or auto-unlock. Private diagnostics can contain secrets.
            pass
    return result_packet(grant, execution, execution_status, exit_code, acceptance)


def outcome(selected, execution, grant, reported, token, store, fetch=plan.github_request):
    require_stage(execution, "outcome")
    check_grant(grant, execution)
    jobs = github_state(execution, token, fetch)
    observed_job(jobs, execution, "admit", completed=True)
    applied = observed_job(jobs, execution, "apply")
    packet = result_packet(grant, execution)
    observation = {"job_id": applied["id"], "status": applied["status"], "conclusion": applied["conclusion"], **packet}
    reference = {"uri": f"https://api.github.com/repos/{execution['repository']}/actions/jobs/{applied['id']}",
                 "sha256": rc.digest(observation)}
    if reported is not None:
        value = reported["snapshot"]
        expected = result_packet(grant, execution, value["execution_status"], value["terraform_exit_code"], value["acceptance"])
        rm.require(value == expected and value["execution_status"] in {"COMPLETED", "UNKNOWN"}
                   and (type(value["terraform_exit_code"]) is int or value["terraform_exit_code"] is None)
                   and value["acceptance"] in {"PASSED", "FAILED", "UNKNOWN"}, "OUTCOME_BINDING_CHANGED")
        reference = evidence_reference(execution, "outcome", value, reported["artifact_id"], token, fetch)
        rm.require(reference == reported["reference"], "OUTCOME_REFERENCE_CHANGED")
        # Preserve verified failures, but a green packet cannot override a failed
        # job (including missing post-steps), cancellation or an interrupted runner.
        reports_success = (value["execution_status"] == "COMPLETED"
                           and value["terraform_exit_code"] == 0 and value["acceptance"] == "PASSED")
        if applied["status"] == "completed" and (applied["conclusion"] == "success"
                or (applied["conclusion"] == "failure" and not reports_success)):
            packet = value
    evidence = {k: v for k, v in packet.items() if k != "schema_version"}
    evidence.update(kind="execution", reference=reference)
    target = selected["resolved"]["configuration"]
    rm.require(grant["binding"]["scope"] == rm.scope(target) and grant["binding"]["target_id"] == selected["resolved"]["id"],
               "OUTCOME_TARGET_CHANGED")
    context = rc.TrustedContext(rm.scope(target), target["coordination"]["parameter_name"],
                               frozenset({"record-outcome"}), grant["binding"], evidence)
    return rc.Coordinator(store, context, lambda _: None).execute("record-outcome", binding=grant["binding"],
                 evidence=evidence, execution_claim_id=grant["claim"]["execution_claim_id"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("approve", "prepare-context", "admit", "download", "apply", "seal-approval",
                                           "seal-outcome", "check-outcome", "outcome"))
    args = parser.parse_args()
    env = os.environ
    try:
        selected, execution = plan.load_selected(env)
        target = selected["resolved"]["configuration"]
        stages = {"approve": "approval", "seal-approval": "approval", "prepare-context": "admit", "admit": "admit",
                  "download": "apply", "apply": "apply", "seal-outcome": "apply", "check-outcome": "apply", "outcome": "outcome"}
        require_stage(execution, stages[args.command])
        source, status = rc.read_json(env["RELEASE_SOURCE"]), rc.read_json(env["RELEASE_STATUS"])
        handoff = rc.read_json(env["RELEASE_CANDIDATE"])
        candidate(selected, source, execution, handoff)
        work = Path(env["RUNNER_TEMP"]) / f"application-apply-{execution['run_id']}-1"
        token = env.get("RELEASE_GITHUB_TOKEN", "")
        if args.command == "approve":
            snapshot = approval_snapshot(selected, source, execution, handoff, token)
            work.mkdir(mode=0o700)
            plan.write_private(work / "approval.json", rc.canonical(snapshot))
        elif args.command.startswith("seal-"):
            kind = args.command.removeprefix("seal-")
            snapshot = rm.json_bytes(plan.regular_bytes(work / f"{kind}.json"))
            reference = evidence_reference(execution, kind, snapshot, env["RELEASE_EVIDENCE_ARTIFACT_ID"], token)
            plan.emit("evidence", {"snapshot": snapshot, "artifact_id": env["RELEASE_EVIDENCE_ARTIFACT_ID"], "reference": reference}, env)
        elif args.command == "check-outcome":
            packet = rm.json_bytes(plan.regular_bytes(work / "outcome.json"))
            rm.require(packet["execution_status"] == "COMPLETED" and packet["terraform_exit_code"] == 0
                       and packet["acceptance"] == "PASSED", "APPLY_OR_ACCEPTANCE_FAILED")
        elif args.command == "prepare-context":
            prepared = prepare_context(selected, source, status, execution, env["SOURCE_READ_TOKEN"])
            work.mkdir(mode=0o700)
            plan.write_private(work / "prepared.json", rc.canonical(prepared))
        elif args.command == "outcome":
            grant = rc.read_json(env["RELEASE_GRANT"])
            reported = rc.read_json(env["RELEASE_OUTCOME"]) if env.get("RELEASE_OUTCOME") else None
            client = plan.aws_session(env, target["region"], target["coordination"]["coordinator_role_arn"])
            result = outcome(selected, execution, grant, reported, token,
                             rc.DynamoStore(client("dynamodb"), target["coordination"]["table_arn"]))
            plan.emit("result", result, env)
            rm.require(result["status"] in {"COMMITTED", "ALREADY_RECORDED"} and result.get("state") == "COMPLETED",
                       "OUTCOME_REQUIRES_RECOVERY")
        else:
            approval = verified_approval(selected, source, execution, handoff, rc.read_json(env["RELEASE_APPROVAL"]), token)
            role = target["coordination"]["coordinator_role_arn"] if args.command == "admit" else (
                target["artifacts"]["download_role_arn"] if args.command == "download" else target["execution"]["apply_role_arn"])
            client = plan.aws_session(env, target["region"], role)
            if args.command == "admit":
                prepared = rm.json_bytes(plan.regular_bytes(work / "prepared.json"))
                verified, _, _ = verify_candidate(prepared, handoff, approval, execution, client("s3"))
                store = rc.DynamoStore(client("dynamodb"), target["coordination"]["table_arn"])
                from job_release import condition_reader, verify_selection
                verify_selection(prepared['jobs'], selected['job_targets'], rm.scope(target))
                grant = admit(prepared, verified, execution, store,
                              lambda name: client("ssm").get_parameter(Name=name, WithDecryption=False)["Parameter"],
                              job_reader=condition_reader(selected['job_targets'], client('dynamodb'), rm.scope(target)))
                plan.emit("grant", grant, env)
            else:
                grant = rc.read_json(env["RELEASE_GRANT"])
                observed_job(github_state(execution, token), execution, "admit", completed=True)
                checkout = plan.ROOT.parent / "application"
                if args.command == "download":
                    _, prepared = plan.prepare(selected, source, status, dict(execution, job="plan"), checkout)
                    verified, manifest, bundle = verify_candidate(prepared, handoff, approval, execution, client("s3"))
                    check_grant(grant, execution, verified)
                    work.mkdir(mode=0o700)
                    plan.write_private(work / "manifest.json", manifest)
                    plan.write_private(work / "plan.zip", bundle)
                else:
                    packet = run_apply(selected, source, status, execution, checkout, work, grant, approval, handoff, env)
                    plan.write_private(work / "outcome.json", rc.canonical(packet))
        return 0
    except Exception:
        # Never echo GitHub, SDK, parser or provider exception payloads.
        print("Application release step failed; no retry or automatic ownership release. Inspect retained metadata.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

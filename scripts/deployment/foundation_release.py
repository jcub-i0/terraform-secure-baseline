#!/usr/bin/env python3
"""Protected normal foundation Apply; all new AWS jobs remain disabled.

This adapter consumes only fixed workflow handoffs and protected configuration.
Terraform and providers remain privileged reviewed code. Ownership is never
released by a cleanup handler, timeout, rerun or caller-supplied success flag.
"""

import argparse
import base64
from copy import deepcopy
from io import BytesIO
import os
from pathlib import Path
import stat
import subprocess
import sys
from urllib.request import urlopen
from zipfile import ZipFile, ZIP_DEFLATED

import application_release_apply as apply
import application_release_plan as plan
import release_coordinator as rc
import release_manifest as rm

ROOT = Path(__file__).resolve().parents[2]
INPUT_SOURCE = "foundation-inputs.json"
PLAN_FILE = "foundation.tfplan"
TEXT_FILE = "foundation-plan.txt"
METADATA_FILE = "foundation-plan-metadata.json"
CHECKSUM_FILE = "foundation-plan.sha256"
BASE_FILES = {rm.INPUT_FILE, rm.LOCK_FILE, PLAN_FILE, TEXT_FILE, METADATA_FILE, CHECKSUM_FILE}
AUTOMATION_PACKAGES = tuple(f"modules/automation/lambda/{name}.zip" for name in
                            ("ec2_isolation", "ec2_rollback", "ip_enrichment"))
RESTORE_PACKAGES = tuple(f"modules/restore_validation/lambda/{name}.zip" for name in ("coordinator", "worker"))
JOB_NAMES = {"plan": "Plan and publish foundation candidate", "approval": "Approve saved foundation plan",
             "admit": "Admit approved foundation release", "apply": "Apply approved foundation plan",
             "outcome": "Record foundation release outcome"}


def registry(raw):
    value = rm.json_bytes(raw)
    rm.fields(value, "schema_version targets", "INVALID_REGISTRY")
    rm.require(type(value["schema_version"]) is int and value["schema_version"] == 1
               and isinstance(value["targets"], dict), "INVALID_REGISTRY")
    return value["targets"]


def validate_target(target):
    rm.fields(target, "cloud_name environment account_id region source backend execution coordination artifacts "
              "terraform_version restore_validation_ca_sha256", "INVALID_FOUNDATION_TARGET")
    rm.require(target["environment"] in {"dev", "staging", "prod"} and rc.text(target["cloud_name"]), "INVALID_ENVIRONMENT")
    source, backend, policy = target["source"], target["backend"], target["execution"]
    rm.fields(source, "repository root allowed_refs", "INVALID_SOURCE_POLICY")
    rm.require(source["root"] == f"environments/{target['environment']}"
               and source["repository"] == policy["repository"]
               and source["allowed_refs"] == [policy["workflow_ref"].split("@", 1)[1]], "FOUNDATION_SOURCE_CHANGED")
    rm.fields(backend, "bucket key region kms_key_id encrypt use_lockfile allowed_account_ids workspace", "INVALID_BACKEND")
    rm.require(backend["key"] == f"baseline/{target['environment']}.tfstate"
               and backend["workspace"] == "default" and backend["encrypt"] is True and backend["use_lockfile"] is True
               and backend["region"] == target["region"] and backend["allowed_account_ids"] == [target["account_id"]],
               "INVALID_BACKEND")
    rm.fields(policy, "repository workflow_ref plan_job apply_job plan_environment apply_environment plan_role_arn apply_role_arn",
              "INVALID_EXECUTION_POLICY")
    rm.require(all(rc.text(v) for v in policy.values()) and policy["plan_job"] == "plan" and policy["apply_job"] == "apply"
               and policy["workflow_ref"] == f"{policy['repository']}/.github/workflows/foundation-release.yml@{source['allowed_refs'][0]}"
               and source["allowed_refs"][0].startswith("refs/heads/")
               and policy["plan_environment"].lower() != policy["apply_environment"].lower(), "INVALID_EXECUTION_POLICY")
    coordination, artifacts = target["coordination"], target["artifacts"]
    rm.fields(coordination, "table_arn coordinator_role_arn parameter_name parameter_arn", "INVALID_COORDINATION")
    arn = coordination["table_arn"].split(":", 5)
    rm.require(len(arn) == 6 and arn[0] == "arn" and arn[2] == "dynamodb" and arn[5].startswith("table/")
               and arn[3:5] == [target["region"], target["account_id"]]
               and not any(c in coordination["table_arn"] for c in "*?"), "INVALID_COORDINATION")
    name = f"/{target['cloud_name']}/{target['environment']}/contracts/foundation/v1"
    rm.require(coordination["parameter_name"] == name and coordination["parameter_arn"] ==
               f"arn:{arn[1]}:ssm:{target['region']}:{target['account_id']}:parameter{name}", "INVALID_PUBLICATION_SCOPE")
    rm.fields(artifacts, "bucket key_prefix kms_key_id upload_role_arn download_role_arn", "INVALID_ARTIFACT_POLICY")
    rm.require(rc.text(backend["bucket"]) and rc.text(artifacts["bucket"]) and artifacts["bucket"] != backend["bucket"]
               and artifacts["key_prefix"] == "foundation-plans/", "INVALID_ARTIFACT_POLICY")
    roles = [policy["plan_role_arn"], policy["apply_role_arn"], coordination["coordinator_role_arn"],
             artifacts["upload_role_arn"], artifacts["download_role_arn"]]
    rm.require(len(set(roles)) == len(roles), "SHARED_AUTHORITY_ROLE")
    for value, prefix in ([ (v, f"arn:{arn[1]}:iam::{target['account_id']}:role/") for v in roles ] +
                          [ (v, f"arn:{arn[1]}:kms:{target['region']}:{target['account_id']}:key/")
                            for v in (backend["kms_key_id"], artifacts["kms_key_id"]) ]):
        rm.require(rc.text(value) and value.startswith(prefix) and len(value) > len(prefix)
                   and not any(c in value for c in "*?"), "AUTHORITY_SCOPE_MISMATCH")
    rm.require(rc.text(target["terraform_version"]) and (target["restore_validation_ca_sha256"] is None
               or rc.is_digest(target["restore_validation_ca_sha256"])), "INVALID_TOOLCHAIN")


def guard(foundation_registry, application_registry, environment, operation):
    """Read the protected default-branch inventories, not a dispatch opt-out."""
    rm.require(environment in {"dev", "staging", "prod"} and operation in
               {"legacy-apply", "legacy-destroy", "reconcile-plan", "reconcile-apply"}, "INVALID_GUARD_REQUEST")
    environments = set()
    for target in registry(foundation_registry).values():
        validate_target(target)
        environments.add(target["environment"])
    for target in registry(application_registry).values():
        rm._target(target)
        environments.add(target["environment"])
    rm.require(environment not in environments or operation == "reconcile-plan", "COORDINATED_ENVIRONMENT_REQUIRES_SUPPORTED_PATH")


def select_target(raw, coordinators, target_id, execution):
    targets = registry(raw)
    # One authoritative foundation backend per workload environment.
    for target in targets.values():
        validate_target(target)
    rm.require(len({t["environment"] for t in targets.values()}) == len(targets), "DUPLICATE_FOUNDATION_ENVIRONMENT")
    target = targets[target_id]
    policy = target["execution"]
    rm.require(execution["run_attempt"] == 1 and execution["repository"] == policy["repository"]
               and execution["workflow_ref"] == policy["workflow_ref"]
               and execution["ref"] == target["source"]["allowed_refs"][0]
               and execution["workflow_sha"] == execution["commit_sha"], "EXECUTION_NOT_ADMITTED")
    coordinator = rm.json_bytes(coordinators)[target["coordination"]["table_arn"]]
    rm.fields(coordinator, "environment cmk_arn", "INVALID_COORDINATOR_CONFIGURATION")
    rm.require(rc.text(coordinator["environment"]) and coordinator["environment"].lower() not in
               {policy["plan_environment"].lower(), policy["apply_environment"].lower()}, "SHARED_COORDINATOR_ENVIRONMENT")
    partition = target["coordination"]["table_arn"].split(":")[1]
    key_prefix = f"arn:{partition}:kms:{target['region']}:{target['account_id']}:key/"
    rm.require(coordinator["cmk_arn"].startswith(key_prefix) and len(coordinator["cmk_arn"]) > len(key_prefix)
               and not any(c in coordinator["cmk_arn"] for c in "*?"), "INVALID_COORDINATOR_KEY")
    return {"resolved": {"id": target_id, "mode": "apply", "origin": {"repository": execution["repository"],
                        "revision": execution["commit_sha"]}, "sha256": rc.digest(target), "configuration": target},
            "coordinator": coordinator}


def verify_application_registration(selected, raw):
    target = selected["resolved"]["configuration"]
    for application in registry(raw).values():
        rm._target(application)
        if application["environment"] != target["environment"]:
            continue
        rm.require(all(application[k] == target[k] for k in ("cloud_name", "account_id", "region", "coordination"))
                   and application["artifacts"]["bucket"] == target["artifacts"]["bucket"]
                   and application["artifacts"]["kms_key_id"] == target["artifacts"]["kms_key_id"],
                   "APPLICATION_FOUNDATION_COORDINATION_MISMATCH")


def source_for(selected, execution):
    target = selected["resolved"]["configuration"]
    return {"repository": execution["repository"], "revision": execution["commit_sha"],
            "root": target["source"]["root"], "ref": execution["ref"]}


def prepare(selected, execution, checkout):
    target = selected["resolved"]["configuration"]
    source = source_for(selected, execution)
    rm.require(execution["run_attempt"] == 1 and plan.git_head(checkout) == source["revision"]
               and plan.git_clean(checkout), "SOURCE_CHECKOUT_CHANGED")
    root = rm.checkout_root(checkout, source["root"])
    rm.require(not any(p.name in {"terraform.tfvars", "terraform.tfvars.json"} or
               p.name.endswith((".auto.tfvars", ".auto.tfvars.json", ".tfstate", ".tfstate.backup"))
               for p in root.iterdir()), "AMBIENT_ROOT_INPUTS")
    inputs = rm.json_bytes(plan.regular_bytes(root / INPUT_SOURCE))
    rm.require(isinstance(inputs, dict), "INVALID_FOUNDATION_INPUTS")
    protected = {"cloud_name": target["cloud_name"], "environment": target["environment"],
                 "primary_region": target["region"], "production_retirement_mode": False, "job_retirement_mode": False}
    rm.require(not set(protected) & set(inputs), "PROTECTED_INPUT_OVERRIDE")
    publication = inputs.get("foundation_application_contract")
    rm.require(isinstance(publication, dict) and "foundation_revision" not in publication, "PUBLICATION_INPUT_REQUIRED")
    inputs.update(protected)
    publication["foundation_revision"] = source["revision"]
    if inputs.get("restore_validation_enabled", False):
        rm.require(rc.is_digest(target["restore_validation_ca_sha256"]), "REVIEWED_RESTORE_CA_REQUIRED")
    packages = AUTOMATION_PACKAGES + (RESTORE_PACKAGES if inputs.get("restore_validation_enabled", False) else ())
    lockfile = plan.regular_bytes(root / rm.LOCK_FILE)
    execution = dict(execution, job="plan")
    jobs = deepcopy(selected.get('jobs', []))
    if 'job_targets' in selected:
        from job_release import verify_selection
        verify_selection(jobs, selected['job_targets'], rm.scope(target))
        configured = set(inputs.get('job_admission_applications', []))
        registered = {p['scope']['application_id'] for p in jobs}
        rm.require(configured == registered, 'FOUNDATION_JOB_REGISTRATION_CHANGED')
    context = {"jobs_sha256": rc.digest(jobs), "target_id": selected["resolved"]["id"], "target_sha256": selected["resolved"]["sha256"],
               "source": source, "inputs_sha256": rc.digest(inputs), "lockfile_sha256": rm.sha256(lockfile),
               "workflow_sha": execution["workflow_sha"], "plan_job": "plan", "apply_job": "apply"}
    return root, {"resolved": deepcopy(selected["resolved"]), "source": source, "execution": execution,
                  "inputs": inputs, "jobs": jobs, "context": context, "packages": list(packages),
                  "toolchain": {"terraform_version": target["terraform_version"], "lockfile_sha256": rm.sha256(lockfile)},
                  "backend": {k: v for k, v in target["backend"].items() if k != "workspace"}}


def bundle_files(raw, prepared):
    rm.require(isinstance(raw, bytes) and len(raw) <= rm.MAX_BUNDLE_BYTES, "BUNDLE_SIZE_LIMIT")
    with ZipFile(BytesIO(raw)) as archive:
        entries = archive.infolist()
        names = BASE_FILES | set(prepared["packages"])
        rm.require(len(entries) == len(names) and {e.filename for e in entries} == names, "UNEXPECTED_BUNDLE_FILES")
        rm.require(sum(e.file_size for e in entries) <= rm.MAX_BUNDLE_BYTES and all(not e.is_dir() and not(e.flag_bits & 1)
                   and stat.S_IFMT(e.external_attr >> 16) in {0, stat.S_IFREG} for e in entries), "UNSAFE_BUNDLE")
        return {e.filename: archive.read(e) for e in entries}


def manifest_for(prepared, bundle, receipt):
    target, execution = prepared["resolved"]["configuration"], prepared["execution"]
    rm.fields(receipt, "bucket key version_id", "INVALID_OBJECT_REFERENCE")
    rm.require(receipt["bucket"] == target["artifacts"]["bucket"] and receipt["key"] ==
               f"foundation-plans/{execution['run_id']}/1/plan.zip" and rc.text(receipt["version_id"])
               and receipt["version_id"] != "null", "OBJECT_REFERENCE_CHANGED")
    files = bundle_files(bundle, prepared)
    rm.require(files[rm.INPUT_FILE] == rc.canonical(prepared["inputs"])
               and rm.sha256(files[rm.LOCK_FILE]) == prepared["toolchain"]["lockfile_sha256"], "PLAN_INPUTS_CHANGED")
    metadata = {"schema_version": 1, "plan_mode": "apply", "terraform_version": prepared["toolchain"]["terraform_version"],
                "github": {"commit_sha": execution["commit_sha"], "repository": execution["repository"],
                "workflow_run_id": execution["run_id"], "workflow_run_attempt": "1", "ref": execution["ref"],
                "actor": execution["actor"], "triggering_actor": execution["triggering_actor"], "workflow_ref": execution["workflow_ref"]},
                "context": prepared["context"]}
    rm.require(rc.canonical(rm.json_bytes(files[METADATA_FILE])) == rc.canonical(metadata), "PLAN_CONTEXT_CHANGED")
    checksums = "".join(f"{rm.sha256(files[name])}  {name}\n" for name in (PLAN_FILE, TEXT_FILE, METADATA_FILE))
    rm.require(files[CHECKSUM_FILE] == checksums.encode(), "PLAN_CHECKSUMS_CHANGED")
    return rc.canonical({"schema_version": 2, "kind": "foundation", "mode": "apply", "prepared": prepared,
                         "artifact": {**receipt, "bundle_sha256": rm.sha256(bundle), "plan_sha256": rm.sha256(files[PLAN_FILE]),
                                      "files": {name: rm.sha256(value) for name, value in sorted(files.items())}}})


def verify_release(prepared, manifest, bundle, receipt, approval, execution):
    rm.require(isinstance(approval, rm.VerifiedApproval) and approval.executor == apply.executor(execution)
               and approval.manifest_sha256 == rm.sha256(manifest), "APPROVAL_BINDING_MISMATCH")
    rm.require(manifest == manifest_for(prepared, bundle, receipt), "MANIFEST_CHANGED")
    target = prepared["resolved"]["configuration"]
    artifact = rm.json_bytes(manifest)["artifact"]
    binding = {"schema_version": 2, "jobs": deepcopy(prepared["jobs"]), "scope": rm.scope(target), "kind": "foundation", "mode": "apply",
               "target_id": prepared["resolved"]["id"],
               "backend": {k: target["backend"][k] for k in ("bucket", "key", "region", "workspace")},
               "executor": apply.executor(execution), "source_revision": prepared["source"]["revision"],
               "approval": approval.reference, "foundation": None,
               "artifact": {k: artifact[k] for k in ("bucket", "key", "version_id", "bundle_sha256", "plan_sha256")}}
    return {"binding": binding, "manifest_sha256": rm.sha256(manifest)}


def verified_approval(selected, execution, handoff, approval, token, fetch=plan.github_request):
    snapshot = apply.approval_snapshot(selected, source_for(selected, execution), execution, handoff, token,
                                       approval["snapshot"], fetch, job_names=JOB_NAMES)
    reference = apply.evidence_reference(execution, "approval", snapshot, approval["artifact_id"], token, fetch,
                                          artifact_prefix="foundation")
    rm.require(reference == approval["reference"], "APPROVAL_REFERENCE_CHANGED")
    return rm.VerifiedApproval(reference, snapshot["manifest_sha256"], snapshot["executor"])


def verify_candidate(prepared, handoff, approval, execution, s3):
    artifacts = prepared["resolved"]["configuration"]["artifacts"]
    manifest = apply.download(s3, handoff["manifest"], artifacts)
    rm.require(rm.sha256(manifest) == handoff["manifest"]["sha256"], "MANIFEST_DIGEST_CHANGED")
    bundle = apply.download(s3, handoff["bundle"], artifacts)
    return verify_release(prepared, manifest, bundle, handoff["bundle"], approval, execution), manifest, bundle


def normal_posture(document, *, planned):
    values = document["planned_values"] if planned else document["values"]
    # Check the resolved output so a future default/source change cannot silently
    # turn normal Apply into retirement preparation.
    rm.require(values["outputs"]["lifecycle_protection"]["value"]["production_retirement_mode"] is False,
               "RETIREMENT_NOT_SUPPORTED")
    resources = apply.state_resources(values["root_module"])
    for resource in resources:
        address = resource["address"]
        # Automation/restore-validation Lambdas are existing foundation services;
        # only application-job runtime delivery is pending qualification here.
        if ".ecs_job_broker" in address or ".ecs_job_scheduler" in address or ".application_jobs" in address:
            apply.disabled_resources([resource])


def publication_from_state(document, prepared, read_publication):
    target = prepared["resolved"]["configuration"]
    context = rc.TrustedContext(rm.scope(target), target["coordination"]["parameter_name"], frozenset())
    current = rc.Coordinator(None, context, read_publication)._current_publication()
    output = document["values"]["outputs"]["foundation_application_contract"]["value"]
    rm.require(output["schema_version"] == 1 and all(output[k] == current[k] for k in ("name", "arn", "version"))
               and output["value_sha256"] == current["terraform_value_sha256"]
               and current["foundation_revision"] == prepared["source"]["revision"], "APPLIED_PUBLICATION_CHANGED")
    return current


def prepare_packages(selected, execution, checkout, work, run=subprocess.run):
    _, prepared = prepare(selected, execution, checkout)
    if not prepared["inputs"].get("restore_validation_enabled", False):
        return
    target = selected["resolved"]["configuration"]
    work.mkdir(mode=0o700)
    url = f"https://truststore.pki.rds.amazonaws.com/{target['region']}/{target['region']}-bundle.pem"
    with urlopen(url, timeout=30) as response:
        ca = response.read(512 * 1024 + 1)
    rm.require(len(ca) <= 512 * 1024 and rm.sha256(ca) == target["restore_validation_ca_sha256"], "RESTORE_CA_CHANGED")
    plan.write_private(work / "rds-ca.pem", ca)
    with (work / "packages.log").open("xb") as log:
        os.chmod(work / "packages.log", 0o600)
        # Package construction gets neither AWS nor GitHub/OIDC credentials.
        child = {k: os.environ[k] for k in ("PATH", "HOME") if k in os.environ}
        child["PYTHONDONTWRITEBYTECODE"] = "1"
        run([sys.executable, str(checkout / "modules/restore_validation/prepare.py"), "--rds-ca-bundle", str(work / "rds-ca.pem")],
            env=child, stdin=subprocess.DEVNULL, stdout=log, stderr=log, check=True)


def run_plan(selected, execution, checkout, work, env, run=subprocess.run):
    apply.require_stage(execution, "plan")
    root, prepared = prepare(selected, execution, checkout)
    rm.require(not (root / ".terraform").exists(), "REUSED_TERRAFORM_DIRECTORY")
    work.mkdir(mode=0o700)
    (work / "tmp").mkdir(mode=0o700)
    plan.write_private(work / "terraform.rc", b'disable_checkpoint = true\n')
    plan.write_private(work / "backend.tfbackend.json", rc.canonical(prepared["backend"]))
    plan.write_private(work / rm.INPUT_FILE, rc.canonical(prepared["inputs"]))
    plan.write_private(work / rm.LOCK_FILE, plan.regular_bytes(root / rm.LOCK_FILE))
    child_env = plan.terraform_environment(env, work, selected["resolved"]["configuration"])
    with (work / "terraform.log").open("xb") as log:
        os.chmod(work / "terraform.log", 0o600)
        def command(argv):
            run(argv, env=child_env, stdin=subprocess.DEVNULL, stdout=log, stderr=log, check=True)
        command(["terraform", f"-chdir={root}", "init", "-input=false", "-no-color", "-reconfigure", "-lockfile=readonly",
                 f"-backend-config={work / 'backend.tfbackend.json'}"])
        plan.verify_backend(root, prepared["backend"])
        command(["bash", str(checkout / "scripts/deployment/terraform-plan-artifact.sh"), "create", "--mode", "apply",
                 "--working-directory", str(root), "--artifact-directory", str(work), "--artifact-basename", "foundation",
                 "--context-json", rc.canonical(prepared["context"]).decode(), "--var-file", str(work / rm.INPUT_FILE)])
        with (work / "planned.json").open("xb") as output:
            os.chmod(work / "planned.json", 0o600)
            run(["terraform", f"-chdir={root}", "show", "-json", str(work / PLAN_FILE)], env=child_env,
                stdin=subprocess.DEVNULL, stdout=output, stderr=log, check=True)
        document = rm.json_bytes(plan.regular_bytes(work / "planned.json"))
        normal_posture(document, planned=True)
        from job_release import plan_inventory
        plan_inventory(document, prepared, foundation=True)
    rm.require(prepare(selected, execution, checkout)[1] == prepared, "PLAN_INPUTS_CHANGED")
    output = BytesIO()
    with ZipFile(output, "w", compression=ZIP_DEFLATED) as bundle:
        for name in sorted(BASE_FILES):
            bundle.writestr(name, plan.regular_bytes(work / name))
        for name in prepared["packages"]:
            bundle.writestr(name, plan.regular_bytes(checkout / name))
    plan.write_private(work / "plan.zip", output.getvalue())
    plan.write_private(work / "prepared.json", rc.canonical(prepared))


def publish(selected, execution, checkout, work, s3):
    _, prepared = prepare(selected, execution, checkout)
    rm.require(rc.canonical(prepared) == plan.regular_bytes(work / "prepared.json"), "PREPARED_CONTEXT_CHANGED")
    bundle = plan.regular_bytes(work / "plan.zip")
    artifacts = selected["resolved"]["configuration"]["artifacts"]
    prefix = f"foundation-plans/{execution['run_id']}/1/"
    receipt = {"bucket": artifacts["bucket"], "key": prefix + "plan.zip", "version_id": "preflight"}
    manifest_for(prepared, bundle, receipt)
    def put(key, body, content_type):
        checksum = base64.b64encode(bytes.fromhex(rm.sha256(body))).decode()
        response = s3.put_object(Bucket=artifacts["bucket"], Key=key, Body=body, ContentType=content_type,
                                 ServerSideEncryption="aws:kms", SSEKMSKeyId=artifacts["kms_key_id"], BucketKeyEnabled=True,
                                 ChecksumSHA256=checksum)
        rm.require(response.get("ResponseMetadata", {}).get("HTTPStatusCode") == 200
                   and response["ResponseMetadata"].get("RetryAttempts") == 0
                   and rc.text(response.get("VersionId")) and response["VersionId"] != "null"
                   and response.get("ChecksumSHA256") == checksum and response.get("ServerSideEncryption") == "aws:kms"
                   and response.get("SSEKMSKeyId") == artifacts["kms_key_id"] and response.get("BucketKeyEnabled") is True,
                   "UPLOAD_NOT_ACKNOWLEDGED")
        return {"bucket": artifacts["bucket"], "key": key, "version_id": response["VersionId"]}
    receipt = put(receipt["key"], bundle, "application/zip")
    manifest = manifest_for(prepared, bundle, receipt)
    manifest_receipt = put(prefix + "manifest.json", manifest, "application/json")
    return {"schema_version": 1, "status": "CANDIDATE", "execution_allowed": False, "target_id": selected["resolved"]["id"],
            "source_revision": execution["commit_sha"], "executor": apply.executor(execution), "bundle": receipt,
            "manifest": {**manifest_receipt, "sha256": rm.sha256(manifest)}}


def run_apply(selected, execution, checkout, work, grant, approval, handoff, env, read_publication, run=subprocess.run):
    apply.require_stage(execution, "apply")
    root, prepared = prepare(selected, execution, checkout)
    bundle = plan.regular_bytes(work / "plan.zip")
    verified = verify_release(prepared, plan.regular_bytes(work / "manifest.json"), bundle, handoff["bundle"], approval, execution)
    apply.check_grant(grant, execution, verified, kind="foundation")
    rm.require(not (root / ".terraform").exists(), "REUSED_TERRAFORM_DIRECTORY")
    (work / "tmp").mkdir(mode=0o700)
    plan.write_private(work / "terraform.rc", b'disable_checkpoint = true\n')
    plan.write_private(work / "backend.tfbackend.json", rc.canonical(prepared["backend"]))
    files = bundle_files(bundle, prepared)
    for name, value in files.items():
        destination = checkout / name if name in prepared["packages"] else work / name
        # Only the explicit package allowlist may be restored outside work.
        if name in prepared["packages"]:
            rm.checkout_root(checkout, str(Path(name).parent))
        plan.write_private(destination, value)
    child_env = plan.terraform_environment(env, work, selected["resolved"]["configuration"])
    packet = apply.result_packet(grant, execution)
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
            rm.require(show(["version", "-json"], "version.json")["terraform_version"] == prepared["toolchain"]["terraform_version"],
                       "TOOLCHAIN_CHANGED")
            document = show(["show", "-json", str(work / PLAN_FILE)], "planned.json")
            normal_posture(document, planned=True)
            from job_release import plan_inventory
            plan_inventory(document, prepared, foundation=True)
            rm.require(prepare(selected, execution, checkout)[1] == prepared and plan.regular_bytes(work / PLAN_FILE) == files[PLAN_FILE]
                       and all(plan.regular_bytes(checkout / name) == files[name] for name in prepared["packages"]), "APPLY_INPUTS_CHANGED")
            try:
                command(["apply", "-input=false", "-no-color", str(work / PLAN_FILE)])
                packet.update(execution_status="COMPLETED", terraform_exit_code=0, acceptance="FAILED")
            except subprocess.CalledProcessError as error:
                packet.update(execution_status="COMPLETED", terraform_exit_code=error.returncode)
            if packet["terraform_exit_code"] == 0:
                document = show(["show", "-json"], "applied.json")
                normal_posture(document, planned=False)
                run(["bash", str(checkout / "scripts/deployment/validate-ecs-release.sh"), prepared["inputs"]["environment"]],
                    env={**child_env, "EXPECTED_ACCOUNT_ID": selected["resolved"]["configuration"]["account_id"]},
                    stdin=subprocess.DEVNULL, stdout=log, stderr=log, check=True)
                packet["publication"] = publication_from_state(document, prepared, read_publication)
                packet["acceptance"] = "PASSED"
        except Exception:
            pass  # Uncertain effects retain ownership; diagnostics stay private.
    return packet


def outcome(selected, execution, grant, reported, token, store, read_publication, fetch=plan.github_request):
    apply.require_stage(execution, "outcome")
    apply.check_grant(grant, execution, kind="foundation")
    target = selected["resolved"]["configuration"]
    rm.require(grant["binding"]["scope"] == rm.scope(target) and grant["binding"]["target_id"] == selected["resolved"]["id"]
               and grant["binding"]["source_revision"] == execution["commit_sha"], "OUTCOME_TARGET_CHANGED")
    jobs = apply.github_state(execution, token, fetch)
    apply.observed_job(jobs, execution, "admit", completed=True, job_names=JOB_NAMES)
    applied = apply.observed_job(jobs, execution, "apply", job_names=JOB_NAMES)
    packet = apply.result_packet(grant, execution)
    observation = {"job_id": applied["id"], "status": applied["status"], "conclusion": applied["conclusion"], **packet}
    reference = {"uri": f"https://api.github.com/repos/{execution['repository']}/actions/jobs/{applied['id']}",
                 "sha256": rc.digest(observation)}
    if reported is not None:
        value = reported["snapshot"]
        expected = apply.result_packet(grant, execution, value["execution_status"], value["terraform_exit_code"], value["acceptance"])
        if "publication" in value:
            expected["publication"] = value["publication"]
        rm.require(value == expected and value["execution_status"] in {"COMPLETED", "UNKNOWN"}
                   and (type(value["terraform_exit_code"]) is int or value["terraform_exit_code"] is None)
                   and value["acceptance"] in {"PASSED", "FAILED", "UNKNOWN"}, "OUTCOME_BINDING_CHANGED")
        reference = apply.evidence_reference(execution, "outcome", value, reported["artifact_id"], token, fetch,
                                              artifact_prefix="foundation")
        rm.require(reference == reported["reference"], "OUTCOME_REFERENCE_CHANGED")
        success = value["execution_status"] == "COMPLETED" and value["terraform_exit_code"] == 0 and value["acceptance"] == "PASSED"
        if applied["status"] == "completed" and (applied["conclusion"] == "success" or
                                                  (applied["conclusion"] == "failure" and not success)):
            packet = value
    evidence = {k: v for k, v in packet.items() if k != "schema_version"}
    evidence.update(kind="execution", reference=reference)
    context = rc.TrustedContext(rm.scope(target), target["coordination"]["parameter_name"], frozenset({"record-outcome"}),
                               grant["binding"], evidence)
    return rc.Coordinator(store, context, read_publication).execute("record-outcome", binding=grant["binding"], evidence=evidence,
                 execution_claim_id=grant["claim"]["execution_claim_id"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("guard", "select", "status", "prepare-packages", "plan", "publish", "approve", "seal-approval",
                                           "admit", "download", "apply", "seal-outcome", "check-outcome", "outcome"))
    parser.add_argument("--environment")
    parser.add_argument("--operation")
    args = parser.parse_args()
    env = os.environ
    try:
        raw = (ROOT / ".github/foundation-release/targets.json").read_bytes()
        if args.command == "guard":
            guard(raw, (ROOT / ".github/application-release/targets.json").read_bytes(), args.environment, args.operation)
            return 0
        execution = plan.identity(env)
        rm.require(plan.git_head(ROOT) == execution["commit_sha"], "PLATFORM_CHECKOUT_CHANGED")
        selected = select_target(raw, (ROOT / ".github/application-release/coordinators.json").read_bytes(), env["RELEASE_TARGET"], execution)
        verify_application_registration(selected, (ROOT / ".github/application-release/targets.json").read_bytes())
        target = selected["resolved"]["configuration"]
        from job_release import load, observe, status_policy, coordinator_policy, verify_selection, condition_reader
        selected['job_targets'] = load(selected, ROOT, foundation=True)
        if args.command == 'status':
            apply.require_stage(execution, 'job-status')
            client = plan.aws_session(env, target['region'], target['coordination']['coordinator_role_arn'])
            plan.emit('jobs', observe(selected['job_targets'], client('dynamodb'))[0], env)
            return 0
        if args.command != 'select':
            selected['jobs'] = rc.read_json(env['RELEASE_JOBS'])
            verify_selection(selected['jobs'], selected['job_targets'], rm.scope(target))
        if args.command == "select":
            plan.emit("selected", selected, env)
            plan.emit("status_policy", status_policy(selected), env)
            plan.emit("coordinator_policy", coordinator_policy(), env)
            return 0
        stages = {"prepare-packages": "plan", "plan": "plan", "publish": "plan", "approve": "approval", "seal-approval": "approval",
                  "admit": "admit", "download": "apply", "apply": "apply", "seal-outcome": "apply", "check-outcome": "apply", "outcome": "outcome"}
        apply.require_stage(execution, stages[args.command])
        work = Path(env["RUNNER_TEMP"]) / f"foundation-release-{execution['run_id']}-1"
        token = env.get("RELEASE_GITHUB_TOKEN", "")
        handoff = rc.read_json(env["RELEASE_CANDIDATE"]) if env.get("RELEASE_CANDIDATE") else None
        if handoff is not None:
            apply.candidate(selected, source_for(selected, execution), execution, handoff)
        if args.command == "prepare-packages":
            prepare_packages(selected, execution, ROOT, work.with_name(work.name + "-packages"))
        elif args.command.startswith("seal-"):
            kind = args.command.removeprefix("seal-")
            snapshot = rm.json_bytes(plan.regular_bytes(work / f"{kind}.json"))
            reference = apply.evidence_reference(execution, kind, snapshot, env["RELEASE_EVIDENCE_ARTIFACT_ID"], token,
                                                   artifact_prefix="foundation")
            plan.emit("evidence", {"snapshot": snapshot, "artifact_id": env["RELEASE_EVIDENCE_ARTIFACT_ID"], "reference": reference}, env)
        elif args.command == "approve":
            snapshot = apply.approval_snapshot(selected, source_for(selected, execution), execution, handoff, token, job_names=JOB_NAMES)
            work.mkdir(mode=0o700)
            plan.write_private(work / "approval.json", rc.canonical(snapshot))
        elif args.command == "check-outcome":
            packet = rm.json_bytes(plan.regular_bytes(work / "outcome.json"))
            rm.require(packet["execution_status"] == "COMPLETED" and packet["terraform_exit_code"] == 0
                       and packet["acceptance"] == "PASSED", "APPLY_OR_ACCEPTANCE_FAILED")
        else:
            role = {"plan": target["execution"]["plan_role_arn"], "publish": target["artifacts"]["upload_role_arn"],
                    "admit": target["coordination"]["coordinator_role_arn"], "download": target["artifacts"]["download_role_arn"],
                    "apply": target["execution"]["apply_role_arn"], "outcome": target["coordination"]["coordinator_role_arn"]}[args.command]
            client = plan.aws_session(env, target["region"], role)
            read_publication = lambda name: client("ssm").get_parameter(Name=name, WithDecryption=False)["Parameter"]
            if args.command == "plan":
                run_plan(selected, execution, ROOT, work, env)
            elif args.command == "publish":
                handoff = publish(selected, execution, ROOT, work, client("s3"))
                plan.emit("handoff", handoff, env)
                with Path(env["GITHUB_STEP_SUMMARY"]).open("a") as summary:
                    summary.write("Candidate foundation plan; review these exact S3 versions using authorized access. "
                                  "Detailed plans remain private. No execution authority.\n\n```json\n" + rc.canonical(handoff).decode() + "\n```\n")
            elif args.command == "outcome":
                grant = rc.read_json(env["RELEASE_GRANT"])
                reported = rc.read_json(env["RELEASE_OUTCOME"]) if env.get("RELEASE_OUTCOME") else None
                result = outcome(selected, execution, grant, reported, token,
                                 rc.DynamoStore(client("dynamodb"), target["coordination"]["table_arn"]), read_publication)
                plan.emit("result", result, env)
                rm.require(result["status"] in {"COMMITTED", "ALREADY_RECORDED"} and result.get("state") == "COMPLETED",
                           "OUTCOME_REQUIRES_RECOVERY")
            else:
                approval = verified_approval(selected, execution, handoff, rc.read_json(env["RELEASE_APPROVAL"]), token)
                _, prepared = prepare(selected, execution, ROOT)
                if args.command == "admit":
                    verified, _, _ = verify_candidate(prepared, handoff, approval, execution, client("s3"))
                    grant = apply.admit(prepared, verified, execution,
                                        rc.DynamoStore(client("dynamodb"), target["coordination"]["table_arn"]), read_publication,
                                        job_reader=condition_reader(selected['job_targets'], client('dynamodb'), rm.scope(target)))
                    plan.emit("grant", grant, env)
                else:
                    grant = rc.read_json(env["RELEASE_GRANT"])
                    apply.observed_job(apply.github_state(execution, token), execution, "admit", completed=True, job_names=JOB_NAMES)
                    if args.command == "download":
                        verified, manifest, bundle = verify_candidate(prepared, handoff, approval, execution, client("s3"))
                        apply.check_grant(grant, execution, verified, kind="foundation")
                        work.mkdir(mode=0o700)
                        plan.write_private(work / "manifest.json", manifest)
                        plan.write_private(work / "plan.zip", bundle)
                    else:
                        packet = run_apply(selected, execution, ROOT, work, grant, approval, handoff, env, read_publication)
                        plan.write_private(work / "outcome.json", rc.canonical(packet))
        return 0
    except rm.ManifestError as error:
        print(f"Foundation release rejected: {error}", file=sys.stderr)
        return 1
    except Exception:
        print("Foundation release rejected; no retry or automatic ownership release. Inspect retained metadata.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

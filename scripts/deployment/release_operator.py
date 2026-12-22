#!/usr/bin/env python3
"""Protected operator adapter. AWS jobs remain disabled in release-operator.yml.

Evidence is a protected, human-reviewed platform attestation. This code binds its
origin, scope and approval; it cannot establish arbitrary AWS-service quiescence.
No command deploys Terraform, revokes credentials or resumes an earlier executor.
"""

import argparse
from copy import deepcopy
from datetime import datetime, timezone
import os
from pathlib import Path
import re
import sys
from urllib.parse import quote

import application_release_apply as apply
import application_release_plan as plan
import foundation_release as foundation
import release_coordinator as rc
import release_manifest as rm

ROOT = Path(__file__).resolve().parents[2]
COMMANDS = {"status", "initialize-blocked", "cancel-before-execution", "resolve"}
JOB_NAMES = {"inspect": "Inspect operator decision", "mutate": "Approve and execute operator decision"}
EVIDENCE_PREFIX = "operator-evidence/"


def select_target(raw, foundation_raw, application_raw, coordinators, target_id, execution):
    """Reuse registered foundation scope; operator policy cannot redirect it."""
    entries = foundation.registry(raw)
    policy = deepcopy(entries[target_id])
    policy.setdefault("require_independent_operator_approval", True)
    rm.fields(policy, "environment role_arn authorized_user_ids require_independent_operator_approval", "INVALID_OPERATOR_POLICY")
    rm.require(type(policy["require_independent_operator_approval"]) is bool
               and isinstance(policy["authorized_user_ids"], list) and policy["authorized_user_ids"]
               and all(rc.integer(v, 1) for v in policy["authorized_user_ids"]), "INVALID_OPERATOR_POLICY")
    rm.require(rc.text(policy["environment"]) and not any(c in policy["environment"] for c in "*?"), "INVALID_OPERATOR_ENVIRONMENT")
    # The foundation selector authenticates its own workflow. Resolve the same
    # configuration here with the operator workflow identity checked separately.
    targets = foundation.registry(foundation_raw)
    for target in targets.values():
        foundation.validate_target(target)
    rm.require(len({t["environment"] for t in targets.values()}) == len(targets), "DUPLICATE_FOUNDATION_ENVIRONMENT")
    target = targets[target_id]
    expected = f"{target['execution']['repository']}/.github/workflows/release-operator.yml@{target['source']['allowed_refs'][0]}"
    rm.require(execution["run_attempt"] == 1 and execution["workflow_ref"] == expected
               and execution["repository"] == target["execution"]["repository"]
               and execution["ref"] == target["source"]["allowed_refs"][0]
               and execution["workflow_sha"] == execution["commit_sha"], "EXECUTION_NOT_ADMITTED")
    coordinator = rm.json_bytes(coordinators)[target["coordination"]["table_arn"]]
    rm.fields(coordinator, "environment cmk_arn", "INVALID_COORDINATOR_CONFIGURATION")
    selected = {"resolved": {"id": target_id, "configuration": target}, "coordinator": coordinator, "operator": policy}
    foundation.verify_application_registration(selected, application_raw)
    subjects = {coordinator["environment"].lower(), target["execution"]["plan_environment"].lower(),
                target["execution"]["apply_environment"].lower()}
    roles = {target["coordination"]["coordinator_role_arn"], target["execution"]["plan_role_arn"],
             target["execution"]["apply_role_arn"], target["artifacts"]["upload_role_arn"], target["artifacts"]["download_role_arn"]}
    for app in foundation.registry(application_raw).values():
        if app["execution"]["repository"].lower() == execution["repository"].lower():
            subjects.update(app["execution"][k].lower() for k in ("plan_environment", "apply_environment"))
        roles.update(app["execution"][k] for k in ("plan_role_arn", "apply_role_arn"))
        roles.update(app["artifacts"][k] for k in ("upload_role_arn", "download_role_arn"))
    partition = target["coordination"]["table_arn"].split(":")[1]
    role_prefix = f"arn:{partition}:iam::{target['account_id']}:role/release-coordination/"
    key_prefix = f"arn:{partition}:kms:{target['region']}:{target['account_id']}:key/"
    rm.require(policy["environment"].lower() not in subjects and policy["role_arn"] not in roles
               and policy["role_arn"].startswith(role_prefix) and len(policy["role_arn"]) > len(role_prefix)
               and coordinator["cmk_arn"].startswith(key_prefix) and len(coordinator["cmk_arn"]) > len(key_prefix)
               and not any(c in policy["role_arn"] + coordinator["cmk_arn"] for c in "*?"), "SHARED_OR_FOREIGN_AUTHORITY")
    return selected


def read_policy(selected):
    policy = plan.status_policy(selected)
    policy["Statement"][0]["Action"] = ["dynamodb:GetItem", "dynamodb:DescribeTable", "dynamodb:Scan"]
    return policy


def context(selected, commands, **kwargs):
    target = selected["resolved"]["configuration"]
    return rc.TrustedContext(rm.scope(target), target["coordination"]["parameter_name"], frozenset(commands), **kwargs)


def table_identity(selected, dynamodb, *, first_use=False):
    target = selected["resolved"]["configuration"]
    arn = target["coordination"]["table_arn"]
    table = dynamodb.describe_table(TableName=arn)["Table"]
    rm.require(table["TableArn"] == arn and table["TableStatus"] == "ACTIVE" and rc.text(table["TableId"]), "TABLE_IDENTITY_UNAVAILABLE")
    identity = {"table_arn": arn, "table_id": table["TableId"], "restored": bool(table.get("RestoreSummary"))}
    if first_use:
        # One bounded, consistent read, with no filter. Existing items (including
        # orphan operation history) forbid initialization. Empty is necessary,
        # but retained first-use provenance still supplies the history assessment.
        page = dynamodb.scan(TableName=arn, ConsistentRead=True, Limit=1, ProjectionExpression="pk")
        rm.require(page["Items"] == [] and not page.get("LastEvaluatedKey"), "EXISTING_COORDINATION_HISTORY")
        identity["empty_confirmed"] = True
    return identity


def snapshot(selected, store, identifier=None):
    controller = rc.Coordinator(store, context(selected, {"status"}), lambda _: None)
    environment, _ = controller._snapshot(None)
    # This live workflow has no lifecycle evidence verifier yet. Never let a
    # legacy cancellation/recovery packet release a lifecycle-owned operation.
    rm.require(environment is None or environment.get("active_lifecycle_id") is None,
               "LIFECYCLE_REQUIRES_PROTECTED_ADAPTER")
    # When status has no explicit ID, observe the active owner in one fresh
    # transaction. The initial lookup only selects that second read's key.
    if identifier is None:
        environment, _ = controller._snapshot(None)
        identifier = environment["active_operation_id"] if environment else None
    environment, operation = controller._snapshot(identifier)
    return {"environment": environment, "operation": operation}


def request(command, identifier, evidence_id):
    rm.require(command in COMMANDS, "UNSUPPORTED_OPERATOR_COMMAND")
    rm.require(identifier is None or rc.is_digest(identifier), "INVALID_OPERATION_ID")
    if command in {"cancel-before-execution", "resolve"}:
        rm.require(identifier is not None, "OPERATION_ID_REQUIRED")
    if command == "initialize-blocked":
        rm.require(identifier is None, "BOOTSTRAP_OPERATION_ID_FORBIDDEN")
    rm.require((command == "status" and evidence_id is None) or
               (command != "status" and isinstance(evidence_id, str) and re.fullmatch(r"[A-Za-z0-9_-]+", evidence_id)),
               "PROTECTED_EVIDENCE_ID_REQUIRED")


def load_evidence(root, evidence_id):
    if evidence_id is None:
        return None
    rm.require(re.fullmatch(r"[A-Za-z0-9_-]+", evidence_id) is not None, "INVALID_EVIDENCE_ID")
    base = root / ".github/release-operator/evidence"
    path = base / (evidence_id + ".json")
    rm.require(path.resolve().is_relative_to(root.resolve()) and not base.is_symlink(), "EVIDENCE_PATH_CHANGED")
    return rm.json_bytes(plan.regular_bytes(path))


def evidence_valid(selected, execution, command, identifier, table, observed, evidence, now):
    if command == "status":
        rm.require(evidence is None, "STATUS_EVIDENCE_FORBIDDEN")
        return
    rm.fields(evidence, "schema_version scope table_id command operation_id snapshot_sha256 attestor_user_id valid_until assessment references",
              "INVALID_OPERATOR_EVIDENCE")
    rm.require(type(evidence["schema_version"]) is int and evidence["schema_version"] == 1
               and evidence["scope"] == context(selected, ()).scope and evidence["table_id"] == table["table_id"]
               and evidence["command"] == command and evidence["operation_id"] == identifier
               and evidence["snapshot_sha256"] == rc.digest(observed), "EVIDENCE_SCOPE_OR_SNAPSHOT_CHANGED")
    rm.require(evidence["attestor_user_id"] == execution["actor_id"]
               and rc.integer(evidence["attestor_user_id"], 1)
               and execution["actor_id"] in selected["operator"]["authorized_user_ids"], "UNAUTHORIZED_ATTESTOR")
    expires = datetime.fromisoformat(evidence["valid_until"].replace("Z", "+00:00"))
    rm.require(expires.tzinfo is not None and now < expires, "EVIDENCE_EXPIRED")
    references = evidence["references"]
    rm.require(isinstance(references, list) and references, "SUPPORTING_REFERENCES_REQUIRED")
    for reference in references:
        rm.fields(reference, "uri sha256", "INVALID_SUPPORTING_REFERENCE")
        rm.require(rc.text(reference["uri"]) and rc.is_digest(reference["sha256"]), "INVALID_SUPPORTING_REFERENCE")
    # References are reviewed by the administrator/reviewer. Never fetch an
    # arbitrary URI or treat these digests as proof of AWS-service quiescence.
    assessment = evidence["assessment"]
    environment, operation = observed["environment"], observed["operation"]
    if command == "initialize-blocked":
        rm.fields(assessment, "first_use history_intact table_empty provenance", "INVALID_BOOTSTRAP_ASSESSMENT")
        rm.require(environment is None and operation is None and not table["restored"] and table.get("empty_confirmed") is True
                   and all(assessment[k] is True for k in ("first_use", "history_intact", "table_empty"))
                   and rc.text(assessment["provenance"]), "FIRST_USE_NOT_ESTABLISHED")
        # Empty/history-intact claims require independently retained bootstrap
        # evidence and an administrator's consistent scan, not DescribeTable.ItemCount.
    else:
        rm.require(environment is not None and operation is not None
                   and environment["active_operation_id"] == identifier and operation["operation_id"] == identifier,
                   "ACTIVE_OPERATION_REQUIRED")
        if command == "cancel-before-execution":
            rm.fields(assessment, "reason", "INVALID_CANCELLATION_ASSESSMENT")
            rm.require(operation["state"] == "RESERVED" and operation["execution_claim_id"] is None
                       and rc.text(assessment["reason"]), "EXECUTION_ALREADY_CLAIMED")
        else:
            rm.fields(assessment, "executor_fenced effects_reconciled fence_maintained fencing reconciliation foundation_disposition",
                      "INVALID_RECOVERY_ASSESSMENT")
            rm.require(operation["state"] in {"EXECUTION_CLAIMED", "RECOVERY_REQUIRED", "STAGE_SUCCEEDED"}
                       and all(assessment[k] is True for k in ("executor_fenced", "effects_reconciled", "fence_maintained"))
                       and all(rc.text(assessment[k]) for k in ("fencing", "reconciliation")), "RECOVERY_NOT_ESTABLISHED")
            disposition = assessment["foundation_disposition"]
            rm.require(disposition in {"BLOCK", "PRESERVE"}
                       and (operation["binding"]["kind"] != "foundation" or disposition == "BLOCK"), "INVALID_RECOVERY_DISPOSITION")


def make_candidate(selected, execution, command, identifier, evidence_id, table, observed, evidence, now):
    request(command, identifier, evidence_id)
    controller = rc.Coordinator(rc.MemoryStore([r for r in observed.values() if r is not None]), context(selected, {"status"}), lambda _: None)
    actual = controller._snapshot(identifier if command != "status" else
                                   (observed["operation"]["operation_id"] if observed["operation"] else None))
    rm.require(actual == (observed["environment"], observed["operation"]), "INVALID_REVIEWED_RECORDS")
    evidence_valid(selected, execution, command, identifier, table, observed, evidence, now)
    return {"schema_version": 1, "execution_allowed": False, "target_id": selected["resolved"]["id"],
            "selection_sha256": rc.digest(selected), "command": command, "operation_id": identifier,
            "execution": {k: execution[k] for k in ("repository", "workflow_ref", "workflow_sha", "commit_sha", "run_id", "run_attempt", "actor_id")},
            "table": table, "snapshot": observed, "snapshot_sha256": rc.digest(observed),
            "evidence_id": evidence_id, "evidence": evidence,
            "evidence_source": None if evidence_id is None else {
                "repository": execution["repository"], "revision": execution["commit_sha"],
                "path": f".github/release-operator/evidence/{evidence_id}.json"}}


def github_actor(execution, token, fetch=plan.github_request):
    run = rm.json_bytes(fetch(f"repos/{execution['repository']}/actions/runs/{execution['run_id']}", token))
    rm.require(run["actor"]["type"] == "User" and run["actor"]["id"] == execution["actor_id"], "ATTESTOR_IDENTITY_CHANGED")


def approval(selected, execution, packet, token, fetch=plan.github_request, *, job_names=JOB_NAMES):
    jobs = apply.github_state(execution, token, fetch)
    github_actor(execution, token, fetch)
    apply.observed_job(jobs, execution, "inspect", completed=True, job_names=job_names)
    job = apply.observed_job(jobs, execution, "mutate", job_names=job_names)
    policy = selected["operator"]
    prefix = f"repos/{execution['repository']}"
    environment = rm.json_bytes(fetch(prefix + "/environments/" + quote(policy["environment"], safe=""), token))
    rules = [r for r in environment["protection_rules"] if r["type"] == "required_reviewers"]
    branches = environment.get("deployment_branch_policy") or {}
    rm.require(environment["name"] == policy["environment"] and rc.integer(environment["id"], 1)
               and environment.get("can_admins_bypass") is False and len(rules) == 1 and rules[0].get("reviewers")
               and rules[0].get("prevent_self_review", False) is policy["require_independent_operator_approval"]
               and (branches.get("protected_branches") is True or branches.get("custom_branch_policies") is True),
               "OPERATOR_APPROVAL_POLICY_CHANGED")
    reviews = rm.json_bytes(fetch(prefix + f"/actions/runs/{execution['run_id']}/approvals", token))
    relevant = [r for r in reviews if any(e["id"] == environment["id"] and e["name"] == environment["name"] for e in r["environments"])]
    rm.require(relevant and all(r["state"] == "approved" for r in relevant), "HUMAN_APPROVAL_REQUIRED")
    reviewers = [r["user"] for r in relevant if r["user"]["type"] == "User"
                 and rc.integer(r["user"]["id"], 1) and r["user"]["id"] in policy["authorized_user_ids"]
                 and (not policy["require_independent_operator_approval"] or r["user"]["id"] != execution["actor_id"])]
    rm.require(reviewers, "AUTHORIZED_REVIEWER_REQUIRED")
    reviewer = sorted(reviewers, key=lambda v: v["id"])[0]
    return {"candidate_sha256": rc.digest(packet), "require_independent_operator_approval": policy["require_independent_operator_approval"],
            "reviewer": {k: reviewer[k] for k in ("id", "login")},
            "environment": {k: environment[k] for k in ("id", "name")}, "mutation_job_id": job["id"]}


def retain(selected, execution, name, value, s3):
    artifacts = selected["resolved"]["configuration"]["artifacts"]
    key = f"{EVIDENCE_PREFIX}{selected['resolved']['id']}/{execution['run_id']}/1/{name}.json"
    body = rc.canonical(value)
    response = s3.put_object(Bucket=artifacts["bucket"], Key=key, Body=body, ContentType="application/json",
                             ServerSideEncryption="aws:kms", SSEKMSKeyId=artifacts["kms_key_id"], BucketKeyEnabled=True)
    rm.require(rc.text(response.get("VersionId")) and response["VersionId"] != "null", "EVIDENCE_VERSION_REQUIRED")
    return {"uri": f"s3://{artifacts['bucket']}/{key}?versionId={quote(response['VersionId'], safe='')}", "sha256": rm.sha256(body)}


def mutate(selected, execution, command, identifier, evidence_id, packet, evidence, store, dynamodb, s3,
           read_publication, token, fetch=plan.github_request, clock=lambda: datetime.now(timezone.utc)):
    apply.require_stage(execution, "mutate")
    rm.require(command != "status", "STATUS_CANNOT_MUTATE")
    # The packet is the fixed inspect job's direct output. Reconstruct its static
    # inputs from protected configuration; current records are compared inside
    # Coordinator.execute, then again atomically by its existing transaction.
    table = table_identity(selected, dynamodb, first_use=command == "initialize-blocked")
    expected = make_candidate(selected, execution, command, identifier, evidence_id, table, packet["snapshot"], evidence, clock())
    rm.require(rc.canonical(packet) == rc.canonical(expected), "DECISION_PACKET_CHANGED")
    review = approval(selected, execution, packet, token, fetch)
    reference = retain(selected, execution, "decision", {"candidate": packet, "approval": review}, s3)
    # A slow evidence write must not silently cross the attestation's validity.
    evidence_valid(selected, execution, command, identifier, table_identity(selected, dynamodb, first_use=command == "initialize-blocked"), packet["snapshot"], evidence, clock())
    operation = packet["snapshot"]["operation"]
    binding = operation["binding"] if operation else None
    verified = None
    if command == "initialize-blocked":
        verified = {"kind": "bootstrap", "reference": reference, "scope": context(selected, ()).scope}
    elif command == "resolve":
        verified = {"kind": "recovery", "reference": reference, "operation_id": identifier,
                    "binding_sha256": operation["binding_sha256"], "executor_fenced": True, "effects_reconciled": True,
                    "foundation_disposition": evidence["assessment"]["foundation_disposition"]}
    trusted = context(selected, {command}, binding=binding, evidence=verified, expected_snapshot_sha256=packet["snapshot_sha256"])
    result = rc.Coordinator(store, trusted, read_publication).execute(command, binding=binding, evidence=verified, identifier=identifier)
    receipt = {"schema_version": 1, "execution_allowed": False, "decision": reference, "result": result}
    try:
        receipt["receipt_reference"] = retain(selected, execution, "result", receipt, s3)
        receipt["receipt_retained"] = True
    except Exception:
        # A failed receipt upload cannot undo a committed transition. Report the
        # actual result, fail the job, and inspect; never resubmit the mutation.
        receipt["receipt_retained"] = False
    return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", choices=("select", "inspect", "mutate"))
    args = parser.parse_args()
    env = os.environ
    try:
        execution = plan.identity(env)
        execution["actor_id"] = int(env["GITHUB_ACTOR_ID"])
        rm.require(plan.git_head(ROOT) == execution["commit_sha"] and plan.git_clean(ROOT), "PLATFORM_CHECKOUT_CHANGED")
        selected = select_target((ROOT / ".github/release-operator/targets.json").read_bytes(),
                                 (ROOT / ".github/foundation-release/targets.json").read_bytes(),
                                 (ROOT / ".github/application-release/targets.json").read_bytes(),
                                 (ROOT / ".github/application-release/coordinators.json").read_bytes(), env["RELEASE_TARGET"], execution)
        command, identifier, evidence_id = env["OPERATOR_COMMAND"], env.get("OPERATOR_OPERATION_ID") or None, env.get("OPERATOR_EVIDENCE_ID") or None
        request(command, identifier, evidence_id)
        if args.stage == "select":
            plan.emit("selected", selected, env)
            plan.emit("read_policy", read_policy(selected), env)
            return 0
        apply.require_stage(execution, args.stage)
        token = env["RELEASE_GITHUB_TOKEN"]
        evidence = load_evidence(ROOT, evidence_id)
        target = selected["resolved"]["configuration"]
        role = target["coordination"]["coordinator_role_arn"] if args.stage == "inspect" else selected["operator"]["role_arn"]
        client = plan.aws_session(env, target["region"], role)
        dynamodb = client("dynamodb")
        store = rc.DynamoStore(dynamodb, target["coordination"]["table_arn"])
        if args.stage == "inspect":
            apply.github_state(execution, token)
            github_actor(execution, token)
            observed = snapshot(selected, store, identifier)
            packet = make_candidate(selected, execution, command, identifier, evidence_id,
                                    table_identity(selected, dynamodb, first_use=command == "initialize-blocked"), observed, evidence, datetime.now(timezone.utc))
            plan.emit("candidate", packet, env)
            with Path(env["GITHUB_STEP_SUMMARY"]).open("a") as summary:
                summary.write("Operator observation/decision; no execution authority. Review this exact packet before approval. "
                              "Attestations require assessment of the referenced evidence.\n\n```json\n" + rc.canonical(packet).decode() + "\n```\n")
            return 0
        packet = rc.read_json(env["OPERATOR_CANDIDATE"])
        receipt = mutate(selected, execution, command, identifier, evidence_id, packet, evidence, store, dynamodb, client("s3"),
                         rc.SsmPublicationReader(client("ssm")), token)
        plan.emit("result", receipt, env)
        with Path(env["GITHUB_STEP_SUMMARY"]).open("a") as summary:
            summary.write("Operator result; no execution authority or automatic retry.\n\n```json\n" + rc.canonical(receipt).decode() + "\n```\n")
        return 0 if receipt["receipt_retained"] and rc.exit_code(receipt["result"]) == 0 else 1
    except Exception:
        # Never print evidence bodies, SDK errors or credentials. Inspect the
        # prepared packet and durable records after any ambiguous write outcome.
        print("Operator request rejected or uncertain; inspect retained evidence and records. No automatic retry or unlock.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

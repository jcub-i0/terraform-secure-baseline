"""Durable retirement transitions in the existing coordination table.

This is a controller, not a live approval/evidence verifier or Terraform runner.
TrustedContext must be supplied by a protected adapter. No AWS clients are created.
"""
from copy import deepcopy
from datetime import datetime
from urllib.parse import parse_qs, unquote, urlsplit
import uuid

import release_coordinator as rc

CONTROL_COMMANDS = {"begin-lifecycle", "cancel-lifecycle", "complete-lifecycle"}
FIELDS = {"pk", "schema_version", "lifecycle_id", "revision", "binding", "binding_sha256",
          "state", "execution_started", "application_results", "foundation_result",
          "closeout_evidence", "created_at", "updated_at"}


def fields(value, names, reason):
    rc.require(isinstance(value, dict) and set(value) == set(names.split()), reason)


def lifecycle_id(binding):
    # Approval/configuration changes conflict with the same dispatch, not create
    # another lifecycle. Later step dispatches have their own operation identities.
    return rc.digest({"scope": binding["scope"], "request": binding["request"]})


def reference(value, storage):
    fields(value, "uri sha256", "INVALID_RETAINED_REFERENCE")
    rc.require(rc.is_digest(value["sha256"]) and rc.text(value["uri"]), "INVALID_RETAINED_REFERENCE")
    uri = urlsplit(value["uri"])
    query = parse_qs(uri.query, keep_blank_values=True)
    key = unquote(uri.path.lstrip("/"))
    rc.require(uri.scheme == "s3" and uri.netloc == storage["bucket"] and not uri.fragment
               and key.startswith(storage["prefix"]) and len(key) > len(storage["prefix"])
               and set(query) == {"versionId"} and len(query["versionId"]) == 1
               and rc.text(query["versionId"][0]) and query["versionId"][0] != "null",
               "UNVERSIONED_OR_UNAPPROVED_EVIDENCE")


def empty_progress():
    return {"last_operation_id": None, "retirement": None}


class LifecycleCoordinator:
    def __init__(self, coordinator):
        self.c = coordinator
        self.store = coordinator.store
        self.context = coordinator.context
        self.scope = coordinator.scope

    def _intent(self, value):
        fields(value, "schema_version scope table_id configuration_revision request approval storage foundation applications",
               "INVALID_LIFECYCLE_BINDING")
        rc.require(type(value["schema_version"]) is int and value["schema_version"] == 1
                   and value["scope"] == self.scope and rc.text(value["table_id"])
                   and rc.is_digest(value["configuration_revision"], 40), "INVALID_LIFECYCLE_SCOPE")
        fields(value["request"], "repository run_id run_attempt", "INVALID_LIFECYCLE_DISPATCH")
        rc.require(rc.text(value["request"]["repository"]) and rc.text(value["request"]["run_id"])
                   and type(value["request"]["run_attempt"]) is int and value["request"]["run_attempt"] == 1,
                   "FRESH_DISPATCH_REQUIRED")
        fields(value["storage"], "bucket prefix", "INVALID_EVIDENCE_STORAGE")
        rc.require(all(rc.text(v) for v in value["storage"].values())
                   and value["storage"]["prefix"].endswith("/"), "INVALID_EVIDENCE_STORAGE")
        reference(value["approval"], value["storage"])
        rc.require(isinstance(value["applications"], dict), "INVALID_APPLICATION_INVENTORY")
        targets = [(value["foundation"], False)] + [(target, True) for target in value["applications"].values()]
        ids, backends, applications, job_tables = set(), set(), set(), set()
        for target, app in targets:
            fields(target, "target_id backend executor artifact_prefix" + (" application_id tables" if app else ""),
                   "INVALID_RETIREMENT_TARGET")
            rc.require(rc.text(target["target_id"]) and target["target_id"] not in ids, "DUPLICATE_TARGET")
            ids.add(target["target_id"])
            backend = target["backend"]
            fields(backend, "bucket key region workspace", "INVALID_BACKEND")
            rc.require(all(rc.text(v) for v in backend.values()) and backend["workspace"] == "default"
                       and backend["region"] == self.scope["region"], "INVALID_BACKEND")
            identity = (backend["bucket"], backend["key"])
            rc.require(identity not in backends, "SHARED_BACKEND")
            backends.add(identity)
            executor = target["executor"]
            fields(executor, "repository workflow_ref job role_arn", "INVALID_RETIREMENT_EXECUTOR")
            rc.require(all(rc.text(v) for v in executor.values()),
                       "INVALID_RETIREMENT_EXECUTOR")
            partition = self.scope["table_arn"].split(":")[1]
            rc.require(executor["role_arn"].startswith(f"arn:{partition}:iam::{self.scope['account_id']}:role/")
                       and not any(c in executor["role_arn"] for c in "*?$")
                       and executor["workflow_ref"].startswith(executor["repository"] + "/.github/workflows/"),
                       "RETIREMENT_AUTHORITY_CHANGED")
            rc.require(rc.text(target["artifact_prefix"]) and target["artifact_prefix"].endswith("/"), "INVALID_PLAN_PREFIX")
            if app:
                rc.require(value["applications"].get(target["target_id"]) == target
                           and rc.text(target["application_id"]) and target["application_id"] not in applications,
                           "APPLICATION_IDENTITY_CHANGED")
                applications.add(target["application_id"])
                fields(target["tables"], "gate ledger", "INVALID_JOB_TABLE_INVENTORY")
                prefix = ":".join(self.scope["table_arn"].split(":")[:5]) + ":table/"
                rc.require(all(rc.text(arn) and arn.startswith(prefix) and not any(c in arn for c in "*?$")
                               for arn in target["tables"].values())
                           and len(set(target["tables"].values())) == 2
                           and not job_tables.intersection(target["tables"].values())
                           and self.scope["table_arn"] not in target["tables"].values(), "JOB_TABLE_SCOPE_CHANGED")
                job_tables.update(target["tables"].values())

    def _identity(self, intent):
        rc.require(self.c.table_identity_reader is not None, "TABLE_IDENTITY_READER_REQUIRED")
        actual = self.c.table_identity_reader()
        rc.require(actual == {"table_arn": self.scope["table_arn"], "table_id": intent["table_id"], "restored": False},
                   "COORDINATION_HISTORY_CHANGED")

    def _lifecycle(self, record):
        rc.require(set(record) == FIELDS and type(record["schema_version"]) is int
                   and record["schema_version"] == 1 and rc.integer(record["revision"]), "INVALID_LIFECYCLE_RECORD")
        self._intent(record["binding"])
        identifier = lifecycle_id(record["binding"])
        rc.require(record["lifecycle_id"] == identifier and record["pk"] == "LIFECYCLE#" + identifier
                   and record["binding_sha256"] == rc.digest(record["binding"])
                   and record["state"] in {"ACTIVE", "RECOVERY_REQUIRED", "COMPLETED", "CANCELLED"}
                   and type(record["execution_started"]) is bool
                   and rc.text(record["created_at"]) and rc.text(record["updated_at"]), "INVALID_LIFECYCLE_RECORD")
        rc.require(isinstance(record["application_results"], dict)
                   and set(record["application_results"]) == set(record["binding"]["applications"]), "INVENTORY_CHANGED")
        for progress in [record["foundation_result"], *record["application_results"].values()]:
            fields(progress, "last_operation_id retirement", "INVALID_PROGRESS")
            rc.require(progress["last_operation_id"] is None or rc.is_digest(progress["last_operation_id"]), "INVALID_PROGRESS")
            receipt = progress["retirement"]
            if receipt is not None:
                fields(receipt, "operation_id binding_sha256 execution_claim_id disposition reference", "INVALID_RETIREMENT_RECEIPT")
                rc.require(receipt["operation_id"] == progress["last_operation_id"]
                           and rc.is_digest(receipt["binding_sha256"]) and rc.text(receipt["execution_claim_id"])
                           and receipt["disposition"] in {"RETIRED", "VERIFIED_ABSENT"}
                           and record["execution_started"], "INVALID_RETIREMENT_RECEIPT")
                reference(receipt["reference"], record["binding"]["storage"])
        if record["state"] == "COMPLETED":
            rc.require(all(p["retirement"] is not None for p in [record["foundation_result"], *record["application_results"].values()]),
                       "INCOMPLETE_RETIREMENT")
        if record["state"] == "CANCELLED":
            rc.require(not record["execution_started"], "EXECUTION_MAY_HAVE_STARTED")
        if record["closeout_evidence"] is not None:
            reference(record["closeout_evidence"], record["binding"]["storage"])
        rc.require((record["closeout_evidence"] is not None) == (record["state"] in {"COMPLETED", "CANCELLED"}),
                   "INVALID_CLOSEOUT")

    def _target(self, life, binding):
        intent = life["binding"]
        if binding["kind"] == "foundation":
            target = intent["foundation"]
        else:
            target = intent["applications"][binding["target_id"]]
        rc.require(binding["target_id"] == target["target_id"] and binding["backend"] == target["backend"], "TARGET_CHANGED")
        return target

    def _step(self, life, binding):
        self.c._binding(binding)
        rc.require(binding["schema_version"] == 3, "LIFECYCLE_BINDING_REQUIRED")
        part = binding["lifecycle"]
        fields(part, "id binding_sha256 action role_arn predecessor preconditions", "INVALID_LIFECYCLE_STEP")
        rc.require(part["id"] == life["lifecycle_id"] and part["binding_sha256"] == life["binding_sha256"]
                   and part["action"] in {"prepare", "destroy"}
                   and binding["mode"] == ("apply" if part["action"] == "prepare" else "destroy"), "STEP_SCOPE_CHANGED")
        target = self._target(life, binding)
        rc.require(part["role_arn"] == target["executor"]["role_arn"]
                   and all(binding["executor"][k] == target["executor"][k] for k in ("repository", "workflow_ref", "job"))
                   and binding["executor"]["run_attempt"] == 1, "RETIREMENT_EXECUTOR_CHANGED")
        artifact = binding["artifact"]
        rc.require(artifact["bucket"] == life["binding"]["storage"]["bucket"]
                   and artifact["key"].startswith(target["artifact_prefix"]), "PLAN_SCOPE_CHANGED")
        reference(binding["approval"], life["binding"]["storage"])
        rc.require(part["predecessor"] is None or rc.is_digest(part["predecessor"]), "INVALID_PREDECESSOR")
        proof = part["preconditions"]
        fields(proof, "reference valid_until writers_fenced effective_quiescence_established applications", "INVALID_PREREQUISITES")
        reference(proof["reference"], life["binding"]["storage"])
        expiry = datetime.fromisoformat(proof["valid_until"].replace("Z", "+00:00"))
        rc.require(expiry.tzinfo is not None and proof["writers_fenced"] is True
                   and proof["effective_quiescence_established"] is True, "QUIESCENCE_NOT_ESTABLISHED")
        expected = set(life["application_results"]) if binding["kind"] == "foundation" else {binding["target_id"]}
        rc.require(isinstance(proof["applications"], dict) and set(proof["applications"]) == expected, "APPLICATION_REQUIREMENTS_CHANGED")
        for item in proof["applications"].values():
            fields(item, "mode source_operation_id", "INVALID_APPLICATION_REQUIREMENT")
            rc.require(item["mode"] in {"LIVE", "RETIRED", "CONTINUATION", "ABSENT"}
                       and (item["source_operation_id"] is None if item["mode"] in {"LIVE", "ABSENT"}
                            else rc.is_digest(item["source_operation_id"])), "INVALID_APPLICATION_REQUIREMENT")

    def _operation(self, life, record):
        rc.require(set(record) == rc.OPERATION_FIELDS and record["schema_version"] == 2, "INVALID_LIFECYCLE_OPERATION")
        self._step(life, record["binding"])
        identifier = rc.operation_id(record["binding"])
        rc.require(record["operation_id"] == identifier and record["pk"] == "OPERATION#" + identifier
                   and record["binding_sha256"] == rc.digest(record["binding"])
                   and record["state"] in rc.STATES and all(rc.text(record[k]) for k in ("created_at", "updated_at")),
                   "INVALID_LIFECYCLE_OPERATION")
        claim = record["execution_claim_id"]
        rc.require(claim is None or (rc.text(claim) and str(uuid.UUID(claim)) == claim), "INVALID_CLAIM")
        if record["state"] == "RESERVED":
            rc.require(claim is None and record["outcome"] is None and record["evidence"] is None, "INVALID_RESERVED_OPERATION")
        elif record["state"] == "EXECUTION_CLAIMED":
            rc.require(claim is not None and record["outcome"] is None and record["evidence"] is None, "INVALID_CLAIMED_OPERATION")
        elif record["state"] == "RECOVERY_REQUIRED":
            rc.require(claim is not None and record["outcome"] is None and record["evidence"] is not None, "INVALID_RECOVERY_OPERATION")
        else:
            rc.require(record["outcome"] in {"SUCCEEDED", "RECOVERED", "CANCELLED_BEFORE_EXECUTION"}, "INVALID_OUTCOME")
            if record["outcome"] == "CANCELLED_BEFORE_EXECUTION":
                rc.require(claim is None and record["evidence"] is None, "INVALID_CANCELLED_OPERATION")
            else:
                rc.require(claim is not None and record["evidence"] is not None, "INVALID_COMPLETED_OPERATION")
        if record["evidence"] is not None:
            self._evidence(life, record, record["evidence"])
            rc.require((record["outcome"] == "RECOVERED") == (record["evidence"]["kind"] == "recovery"), "INVALID_OUTCOME_EVIDENCE")
            if record["outcome"] == "SUCCEEDED":
                rc.require(self._successful(record["evidence"]), "UNACCEPTED_SUCCESS")

    def snapshot(self, identifier=None, *, intent=None):
        first = self.store.read(["ENVIRONMENT"])[0]
        rc.require(first is not None, "UNINITIALIZED")
        self.c._environment(first)
        lid = lifecycle_id(intent) if intent is not None else first.get("active_lifecycle_id")
        rc.require(rc.is_digest(lid), "LIFECYCLE_ID_REQUIRED")
        operation_id = identifier or first["active_operation_id"]
        keys = ["ENVIRONMENT", "LIFECYCLE#" + lid] + (["OPERATION#" + operation_id] if operation_id else [])
        records = self.store.read(keys)
        env, life = records[:2]
        rc.require(env == first, "SNAPSHOT_CHANGED")
        operation = records[2] if operation_id else None
        if life is not None:
            self._lifecycle(life)
            self._identity(life["binding"])
            if life["state"] in {"ACTIVE", "RECOVERY_REQUIRED"}:
                rc.require(env.get("active_lifecycle_id") == lid, "LIFECYCLE_NOT_OWNER")
            else:
                rc.require(env.get("active_lifecycle_id") != lid, "TERMINAL_LIFECYCLE_OWNS_ENVIRONMENT")
            if operation is not None:
                self._operation(life, operation)
                if operation["state"] != "COMPLETED":
                    rc.require(env["active_operation_id"] == operation_id, "OPERATION_NOT_OWNER")
            if env["active_operation_id"] == operation_id and operation_id is not None:
                rc.require(operation is not None and operation["state"] != "COMPLETED", "MISSING_ACTIVE_OPERATION")
            if env.get("active_lifecycle_id") == lid and life["state"] == "RECOVERY_REQUIRED":
                rc.require(env["active_operation_id"] is not None, "MISSING_RECOVERY_OWNER")
        else:
            rc.require(env.get("active_lifecycle_id") != lid and operation is None, "MISSING_LIFECYCLE_HISTORY")
        return {"environment": env, "lifecycle": life, "operation": operation}

    def _source(self, life, identifier):
        record = self.store.read(["OPERATION#" + identifier])[0]
        rc.require(record is not None, "MISSING_OPERATION_HISTORY")
        self._operation(life, record)
        # Continuations retain their original proof chain. Missing history or
        # a cycle is not evidence that a partial teardown completed safely.
        seen = {identifier}
        child = record
        while child["binding"]["lifecycle"]["predecessor"] is not None:
            previous_id = child["binding"]["lifecycle"]["predecessor"]
            rc.require(previous_id not in seen, "CYCLIC_OPERATION_HISTORY")
            seen.add(previous_id)
            previous = self.store.read(["OPERATION#" + previous_id])[0]
            rc.require(previous is not None, "MISSING_OPERATION_HISTORY")
            self._operation(life, previous)
            rc.require(previous["outcome"] == "RECOVERED" and previous["evidence"]["disposition"] == "RETRY_REQUIRED"
                       and previous["binding"]["target_id"] == child["binding"]["target_id"]
                       and previous["binding"]["lifecycle"]["action"] == child["binding"]["lifecycle"]["action"],
                       "INVALID_CONTINUATION_HISTORY")
            child = previous
        return record

    def _progress(self, life, binding):
        return life["foundation_result"] if binding["kind"] == "foundation" else life["application_results"][binding["target_id"]]

    def _receipt(self, operation):
        evidence = operation["evidence"]
        return {"operation_id": operation["operation_id"], "binding_sha256": operation["binding_sha256"],
                "execution_claim_id": operation["execution_claim_id"], "disposition": evidence["retirement_disposition"],
                "reference": deepcopy(evidence["reference"])}

    def _verify_receipt(self, life, progress, target_id):
        receipt = progress["retirement"]
        rc.require(receipt is not None, "RETIREMENT_RESULT_REQUIRED")
        source = self._source(life, receipt["operation_id"])
        rc.require(source["binding"]["target_id"] == target_id
                   and source["state"] == "COMPLETED" and source["binding"]["mode"] == "destroy"
                   and (source["outcome"] == "SUCCEEDED" or (source["outcome"] == "RECOVERED"
                        and source["evidence"]["disposition"] == "VERIFIED_COMPLETED"))
                   and self._receipt(source) == receipt, "RETIREMENT_RECEIPT_CHANGED")

    def _prerequisites(self, life, binding):
        proof = binding["lifecycle"]["preconditions"]
        rc.require(datetime.fromisoformat(proof["valid_until"].replace("Z", "+00:00")) >
                   datetime.fromisoformat(self.c.clock().replace("Z", "+00:00")), "QUIESCENCE_EVIDENCE_EXPIRED")
        progress = self._progress(life, binding)
        rc.require(progress["retirement"] is None and life["foundation_result"]["retirement"] is None, "TARGET_ALREADY_RETIRED")
        predecessor = binding["lifecycle"]["predecessor"]
        if predecessor is not None:
            previous = self._source(life, predecessor)
            rc.require(progress["last_operation_id"] == predecessor and previous["outcome"] == "RECOVERED"
                       and previous["evidence"]["disposition"] == "RETRY_REQUIRED"
                       and previous["binding"]["target_id"] == binding["target_id"]
                       and previous["binding"]["lifecycle"]["action"] == binding["lifecycle"]["action"]
                       and (previous["binding"]["executor"]["repository"], previous["binding"]["executor"]["run_id"]) !=
                           (binding["executor"]["repository"], binding["executor"]["run_id"]), "CONTINUATION_NOT_APPROVED")
        elif progress["last_operation_id"] is not None:
            previous = self._source(life, progress["last_operation_id"])
            rc.require(previous["outcome"] != "RECOVERED" or previous["evidence"]["disposition"] != "RETRY_REQUIRED",
                       "RECOVERY_LINK_REQUIRED")
        live_apps = set()
        for target_id, expected in proof["applications"].items():
            item = life["application_results"][target_id]
            mode = expected["mode"]
            if mode == "RETIRED":
                self._verify_receipt(life, item, target_id)
                rc.require(expected["source_operation_id"] == item["retirement"]["operation_id"], "RETIREMENT_RESULT_CHANGED")
            else:
                rc.require(item["retirement"] is None, "RETIRED_APPLICATION_CANNOT_REENTER")
                if mode == "LIVE":
                    live_apps.add(target_id)
                elif mode == "CONTINUATION":
                    rc.require(binding["kind"] == "application" and predecessor is not None
                               and expected["source_operation_id"] == predecessor, "CONTINUATION_NOT_APPROVED")
                else:
                    rc.require(binding["kind"] == "application" and binding["mode"] == "destroy"
                               and item["last_operation_id"] is None, "ABSENCE_CANNOT_REPLACE_HISTORY")
            if binding["kind"] == "foundation" and binding["mode"] == "destroy":
                rc.require(mode == "RETIRED", "APPLICATIONS_MUST_RETIRE_FIRST")
        expected_jobs = {life["binding"]["applications"][key]["application_id"]: key for key in live_apps}
        rc.require(len(binding["jobs"]) == len(expected_jobs), "LIVE_JOB_REQUIREMENTS_CHANGED")
        for job in binding["jobs"]:
            target_id = expected_jobs.pop(job["scope"]["application_id"])
            target = life["binding"]["applications"][target_id]
            rc.require(job["mode"] == "DRAINED" and job["target_id"] == target_id
                       and all(job["tables"][name]["table_arn"] == arn for name, arn in target["tables"].items()),
                       "LIVE_JOB_SCOPE_CHANGED")
        rc.require(not expected_jobs, "LIVE_JOB_REQUIREMENTS_CHANGED")
        if binding["jobs"]:
            rc.require(self.c.job_reader is not None, "LIVE_JOB_READER_REQUIRED")
            checks = self.c.job_reader(binding["jobs"])
            rc.require(isinstance(checks, list) and len(checks) == 2 * len(binding["jobs"]), "LIVE_JOB_CHECKS_REQUIRED")
            return checks
        return []

    def _evidence(self, life, operation, evidence):
        common = "kind reference operation_id binding_sha256 execution_claim_id retirement_disposition"
        if evidence.get("kind") == "execution":
            fields(evidence, common + " executor execution_status terraform_exit_code acceptance", "INVALID_EXECUTION_EVIDENCE")
            rc.require(evidence["executor"] == operation["binding"]["executor"]
                       and evidence["execution_status"] in {"COMPLETED", "UNKNOWN"}
                       and (type(evidence["terraform_exit_code"]) is int or evidence["terraform_exit_code"] is None)
                       and evidence["acceptance"] in {"PASSED", "FAILED", "UNKNOWN"}, "INVALID_EXECUTION_EVIDENCE")
        else:
            fields(evidence, common + " executor_fenced effects_reconciled fence_maintained disposition", "INVALID_RECOVERY_EVIDENCE")
            rc.require(evidence["kind"] == "recovery" and evidence["executor_fenced"] is True
                       and evidence["effects_reconciled"] is True and evidence["fence_maintained"] is True
                       and evidence["disposition"] in {"VERIFIED_COMPLETED", "RETRY_REQUIRED"}, "RECOVERY_NOT_ESTABLISHED")
        reference(evidence["reference"], life["binding"]["storage"])
        rc.require(evidence["operation_id"] == operation["operation_id"]
                   and evidence["binding_sha256"] == operation["binding_sha256"]
                   and evidence["execution_claim_id"] == operation["execution_claim_id"], "OUTCOME_BINDING_CHANGED")
        if self._successful(evidence):
            binding = operation["binding"]
            expected = {"PREPARED"} if binding["mode"] == "apply" else {"RETIRED"}
            if binding["kind"] == "application" and binding["lifecycle"]["preconditions"]["applications"][binding["target_id"]]["mode"] == "ABSENT":
                expected = {"VERIFIED_ABSENT"}
            rc.require(evidence["retirement_disposition"] in expected, "RETIREMENT_ACCEPTANCE_REQUIRED")
        else:
            rc.require(evidence["retirement_disposition"] is None, "UNVERIFIED_RETIREMENT_RESULT")

    @staticmethod
    def _successful(evidence):
        return ((evidence["kind"] == "execution" and evidence["execution_status"] == "COMPLETED"
                 and evidence["terraform_exit_code"] == 0 and evidence["acceptance"] == "PASSED")
                or (evidence["kind"] == "recovery" and evidence["disposition"] == "VERIFIED_COMPLETED"))

    def _result(self, command, status, reason, snapshot=None):
        snapshot = snapshot or {}
        env, life, operation = (snapshot.get(k) for k in ("environment", "lifecycle", "operation"))
        result = self.c._result(command, status, reason, operation["operation_id"] if operation else None, operation, env)
        result.update(lifecycle_id=life["lifecycle_id"] if life else None,
                      lifecycle_state=life["state"] if life else None,
                      lifecycle_revision=life["revision"] if life else None,
                      active_lifecycle_id=env.get("active_lifecycle_id") if env else None)
        return result

    def execute(self, command, *, binding=None, evidence=None, execution_claim_id=None, identifier=None):
        try:
            rc.require(command in rc.COMMANDS and command in self.context.permitted_commands, "COMMAND_NOT_AUTHORIZED")
            intent = self.context.lifecycle_binding
            if intent is not None:
                self._intent(intent)
                self._identity(intent)
            rc.require(command == "status" or intent is not None, "LIFECYCLE_NOT_APPROVED")
            if binding is not None:
                rc.require(binding == self.context.binding and binding.get("schema_version") == 3, "BINDING_NOT_APPROVED")
                computed = rc.operation_id(binding)
                rc.require(identifier is None or identifier == computed, "OPERATION_ID_CHANGED")
                identifier = computed
            rc.require(identifier is None or rc.is_digest(identifier), "INVALID_OPERATION_ID")
            snapshot = self.snapshot(identifier, intent=intent)
            env, life, operation = (snapshot[k] for k in ("environment", "lifecycle", "operation"))
            if command == "status":
                result = self._result(command, "OBSERVED", "SNAPSHOT", snapshot)
                result["snapshot"] = deepcopy(snapshot)
                return result
            if life is not None:
                rc.require(life["binding"] == intent, "LIFECYCLE_BINDING_CONFLICT")
            if command in CONTROL_COMMANDS | {"resolve"}:
                rc.require(rc.is_digest(self.context.expected_snapshot_sha256)
                           and rc.digest(snapshot) == self.context.expected_snapshot_sha256, "REVIEWED_SNAPSHOT_CHANGED")
            if command == "begin-lifecycle":
                if life is not None:
                    return self._result(command, "ALREADY_RECORDED", "LIFECYCLE_EXISTS", snapshot)
                rc.require(env["active_operation_id"] is None and env.get("active_lifecycle_id") is None, "ENVIRONMENT_BUSY")
                now = self.c.clock()
                new_env = deepcopy(env)
                self.c._block(new_env)
                new_env.update(schema_version=2, active_lifecycle_id=lifecycle_id(intent))
                new_life = {"pk": "LIFECYCLE#" + lifecycle_id(intent), "schema_version": 1,
                            "lifecycle_id": lifecycle_id(intent), "revision": 0, "binding": deepcopy(intent),
                            "binding_sha256": rc.digest(intent), "state": "ACTIVE", "execution_started": False,
                            "application_results": {k: empty_progress() for k in intent["applications"]},
                            "foundation_result": empty_progress(), "closeout_evidence": None,
                            "created_at": now, "updated_at": now}
                return self._commit(command, snapshot, {"environment": new_env, "lifecycle": new_life, "operation": None})
            rc.require(life is not None, "LIFECYCLE_NOT_FOUND")
            if command in {"cancel-lifecycle", "complete-lifecycle"}:
                rc.require(binding is None and evidence == self.context.evidence, "CLOSEOUT_NOT_APPROVED")
                fields(evidence, "kind lifecycle_id binding_sha256 reference acceptance", "INVALID_CLOSEOUT_EVIDENCE")
                reference(evidence["reference"], intent["storage"])
                rc.require(evidence["kind"] == command and evidence["lifecycle_id"] == life["lifecycle_id"]
                           and evidence["binding_sha256"] == life["binding_sha256"] and evidence["acceptance"] == "PASSED", "CLOSEOUT_NOT_ESTABLISHED")
                desired = "CANCELLED" if command == "cancel-lifecycle" else "COMPLETED"
                if life["state"] == desired:
                    rc.require(life["closeout_evidence"] == evidence["reference"], "CLOSEOUT_CONFLICT")
                    return self._result(command, "ALREADY_RECORDED", "LIFECYCLE_CLOSED", snapshot)
                rc.require(life["state"] == "ACTIVE" and env["active_operation_id"] is None, "LIFECYCLE_BUSY")
                if command == "cancel-lifecycle":
                    rc.require(not life["execution_started"], "EXECUTION_MAY_HAVE_STARTED")
                else:
                    self._verify_receipt(life, life["foundation_result"], intent["foundation"]["target_id"])
                    for target_id, progress in life["application_results"].items():
                        self._verify_receipt(life, progress, target_id)
                following = deepcopy(snapshot)
                following["environment"]["active_lifecycle_id"] = None
                following["lifecycle"].update(state=desired, closeout_evidence=deepcopy(evidence["reference"]))
                return self._commit(command, snapshot, following)
            rc.require(binding is not None, "STEP_BINDING_REQUIRED")
            self._step(life, binding)
            if operation is not None:
                rc.require(operation["binding"] == binding, "BINDING_CONFLICT")
                if command == "reserve":
                    return self._result(command, "ALREADY_RECORDED", "OPERATION_EXISTS", snapshot)
                if command == "claim-execution" and operation["state"] != "RESERVED":
                    return self._result(command, "ALREADY_RECORDED", "EXECUTION_NOT_FRESH", snapshot)
                if command == "cancel-before-execution" and operation["outcome"] == "CANCELLED_BEFORE_EXECUTION":
                    return self._result(command, "ALREADY_RECORDED", "OPERATION_CANCELLED", snapshot)
                if command in {"record-outcome", "resolve"}:
                    rc.require(evidence == self.context.evidence, "EVIDENCE_NOT_VERIFIED")
                    self._evidence(life, operation, evidence)
                    if operation["state"] == "COMPLETED" or (operation["state"] == "RECOVERY_REQUIRED" and evidence == operation["evidence"]):
                        rc.require(evidence == operation["evidence"], "OUTCOME_CONFLICT")
                        return self._result(command, "ALREADY_RECORDED", "OUTCOME_RECORDED", snapshot)
            rc.require(life["state"] in {"ACTIVE", "RECOVERY_REQUIRED"} and env.get("active_lifecycle_id") == life["lifecycle_id"], "LIFECYCLE_NOT_ACTIVE")
            following = deepcopy(snapshot)
            updated, changed = following["environment"], following["lifecycle"]
            checks = []
            if command == "reserve":
                rc.require(operation is None and env["active_operation_id"] is None and life["state"] == "ACTIVE", "ENVIRONMENT_BUSY")
                checks = self._prerequisites(life, binding)
                now = self.c.clock()
                following["operation"] = {"pk": "OPERATION#" + identifier, "schema_version": 2,
                    "operation_id": identifier, "binding": deepcopy(binding), "binding_sha256": rc.digest(binding),
                    "state": "RESERVED", "execution_claim_id": None, "outcome": None, "evidence": None,
                    "created_at": now, "updated_at": now}
                updated["active_operation_id"] = identifier
            else:
                rc.require(operation is not None and env["active_operation_id"] == identifier, "OPERATION_NOT_OWNER")
                op = following["operation"]
                if command == "claim-execution":
                    rc.require(life["state"] == "ACTIVE", "RECOVERY_REQUIRED")
                    checks = self._prerequisites(life, binding)
                    op.update(state="EXECUTION_CLAIMED", execution_claim_id=str(uuid.uuid4()))
                    changed["execution_started"] = True
                elif command == "cancel-before-execution":
                    rc.require(operation["state"] == "RESERVED", "EXECUTION_MAY_HAVE_STARTED")
                    op.update(state="COMPLETED", outcome="CANCELLED_BEFORE_EXECUTION")
                    updated["active_operation_id"] = None
                elif command in {"record-outcome", "resolve"}:
                    rc.require(operation["state"] in {"EXECUTION_CLAIMED", "RECOVERY_REQUIRED"}, "EXECUTION_NOT_CLAIMED")
                    if command == "record-outcome":
                        rc.require(operation["state"] == "EXECUTION_CLAIMED" and evidence["kind"] == "execution"
                                   and execution_claim_id == operation["execution_claim_id"], "EXECUTOR_OR_CLAIM_MISMATCH")
                    else:
                        rc.require(evidence["kind"] == "recovery", "RECOVERY_EVIDENCE_REQUIRED")
                    op["evidence"] = deepcopy(evidence)
                    if command == "resolve" or self._successful(evidence):
                        op.update(state="COMPLETED", outcome="RECOVERED" if command == "resolve" else "SUCCEEDED")
                        updated["active_operation_id"] = None
                        changed["state"] = "ACTIVE"
                        progress = self._progress(changed, binding)
                        progress["last_operation_id"] = identifier
                        if binding["mode"] == "destroy" and self._successful(evidence):
                            progress["retirement"] = self._receipt(op)
                    else:
                        op["state"] = "RECOVERY_REQUIRED"
                        changed["state"] = "RECOVERY_REQUIRED"
                else:
                    raise ValueError("UNSUPPORTED_LIFECYCLE_COMMAND")
            return self._commit(command, snapshot, following, checks)
        except rc.StoreUncertain:
            return self._result(command, "UNCERTAIN", "WRITE_ACKNOWLEDGEMENT_UNKNOWN")
        except rc.StoreRejected:
            return self._result(command, "REJECTED", "CONDITIONAL_WRITE_REJECTED")
        except rc.StoreReadError:
            return self._result(command, "ERROR", "SNAPSHOT_UNAVAILABLE")
        except (ValueError, TypeError, KeyError, AttributeError, OverflowError):
            return self._result(command, "REJECTED", "INVALID_LIFECYCLE_TRANSITION_OR_EVIDENCE")

    def _commit(self, command, before, after, checks=()):
        now = self.c.clock()
        after["environment"]["revision"] = before["environment"]["revision"] + 1
        after["environment"]["updated_at"] = now
        after["lifecycle"]["revision"] = before["lifecycle"]["revision"] + 1 if before["lifecycle"] else 0
        after["lifecycle"]["updated_at"] = now
        if after["operation"] is not None:
            after["operation"]["updated_at"] = now
        self.c._environment(after["environment"])
        self._lifecycle(after["lifecycle"])
        if after["operation"] is not None:
            self._operation(after["lifecycle"], after["operation"])
        self._identity(after["lifecycle"]["binding"])
        if command in {"reserve", "claim-execution"}:
            expiry = after["operation"]["binding"]["lifecycle"]["preconditions"]["valid_until"]
            rc.require(datetime.fromisoformat(expiry.replace("Z", "+00:00")) >
                       datetime.fromisoformat(self.c.clock().replace("Z", "+00:00")), "QUIESCENCE_EVIDENCE_EXPIRED")
        keys = [k for k in ("environment", "lifecycle", "operation") if after[k] is not None]
        self.store.commit([before[k] for k in keys], [after[k] for k in keys], checks)
        status = "EXECUTION_GRANTED" if command == "claim-execution" else "COMMITTED"
        return self._result(command, status, "FRESH_CLAIM_COMMITTED" if command == "claim-execution" else "TRANSITION_COMMITTED", after)

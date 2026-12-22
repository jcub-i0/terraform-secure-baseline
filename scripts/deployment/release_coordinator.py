#!/usr/bin/env python3
"""Protected release coordination, with an offline-only command-line harness.

The future protected runner must authenticate/verify TrustedContext independently
of command input. This module neither verifies GitHub approvals nor starts Apply.
AWS adapters accept injected clients; the CLI never constructs AWS clients.
"""

import argparse
from copy import deepcopy
from dataclasses import dataclass
from datetime import datetime, timezone
from decimal import Decimal
import hashlib
import json
from pathlib import Path
import re
import sys
from threading import RLock
import unicodedata
import uuid


COMMANDS = (
    "initialize-blocked", "status", "reserve", "claim-execution",
    "record-outcome", "cancel-before-execution", "resolve",
    "claim-stage", "accept-release",
    "begin-lifecycle", "cancel-lifecycle", "complete-lifecycle",
)
# Lifecycle records share STATES and OPERATION_FIELDS. Staged application
# operations keep their additional state and receipts in a separate schema.
STAGED_OPERATION_SCHEMA = 3
STAGE_JOBS = {"register-worker", "promote-launcher"}
STAGE_COMMANDS = {"claim-stage", "accept-release"}
STATES = {"RESERVED", "EXECUTION_CLAIMED", "RECOVERY_REQUIRED", "COMPLETED"}
ENVIRONMENT_FIELDS = {
    "pk", "schema_version", "scope", "revision", "eligibility",
    "eligibility_epoch", "publication", "active_operation_id", "updated_at",
}
OPERATION_FIELDS = {
    "pk", "schema_version", "operation_id", "binding", "binding_sha256",
    "state", "execution_claim_id", "outcome", "evidence", "created_at", "updated_at",
}


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def canonical(value):
    """Version-1 binding serialization; never use this for raw SSM Value hashes."""
    return json.dumps(value, sort_keys=True, separators=(",", ":"),
                      ensure_ascii=False, allow_nan=False).encode("utf-8")


def digest(value):
    return hashlib.sha256(canonical(value)).hexdigest()


def is_digest(value, length=64):
    return isinstance(value, str) and re.fullmatch(f"[0-9a-f]{{{length}}}", value) is not None


def text(value):
    return isinstance(value, str) and bool(value.strip())


def integer(value, minimum=0):
    return type(value) is int and value >= minimum


def read_json(value):
    def pairs(items):
        result = {}
        for key, entry in items:
            require(key not in result, "DUPLICATE_JSON_KEY")
            result[key] = entry
        return result

    def invalid_number(_):
        raise ValueError("INVALID_JSON_NUMBER")

    return json.loads(value, object_pairs_hook=pairs, parse_constant=invalid_number)


def operation_id(binding):
    """Plan changes collide intentionally; a plan digest is not a new operation."""
    executor = binding["executor"]
    identity = {
        "schema_version": 1, "scope": binding["scope"],
        "target_id": binding["target_id"], "kind": binding["kind"],
        "mode": binding["mode"], "repository": executor["repository"],
        "run_id": executor["run_id"], "run_attempt": executor["run_attempt"],
    }
    if binding["schema_version"] == 3:
        identity["lifecycle_id"] = binding["lifecycle"]["id"]
        identity["action"] = binding["lifecycle"]["action"]
    return digest(identity)


def _successful(evidence):
    return (evidence["execution_status"] == "COMPLETED"
            and type(evidence["terraform_exit_code"]) is int and evidence["terraform_exit_code"] == 0
            and evidence["acceptance"] == "PASSED")


def _next_stage(previous, binding):
    """Only a separately reviewed promotion may follow worker registration."""
    prior = previous["binding"]
    require(previous["state"] == "STAGE_SUCCEEDED" and prior["executor"]["job"] == "register-worker"
            and binding["executor"] == dict(prior["executor"], job="promote-launcher"),
            "INVALID_STAGE_ORDER")
    # Keep the owner, source, backend, workflow, foundation and drained snapshot
    # fixed. Each mutation has its own approval and immutable saved plan.
    require(binding == dict(prior, executor=binding["executor"], approval=binding["approval"],
                            artifact=binding["artifact"]), "RELEASE_BINDING_CHANGED")
    old, new = prior["artifact"], binding["artifact"]
    require(binding["approval"]["sha256"] != prior["approval"]["sha256"]
            and new["bucket"] == old["bucket"]
            and (new["key"], new["version_id"]) != (old["key"], old["version_id"])
            and new["plan_sha256"] != old["plan_sha256"] and new["bundle_sha256"] != old["bundle_sha256"],
            "STAGE_REVIEW_NOT_FRESH")


@dataclass(frozen=True)
class TrustedContext:
    """Verified upstream decisions, NOT authentication merely by Python type.

    permitted_commands, binding and evidence must come from protected policy /
    approval / executor verification. Never deserialize an ordinary caller's
    request into this object in a live runner. The fixture CLI is offline only.
    """

    scope: dict
    parameter_name: str
    permitted_commands: frozenset
    binding: dict | None = None
    evidence: dict | None = None
    expected_snapshot_sha256: str | None = None
    lifecycle_binding: dict | None = None


class StoreRejected(Exception):
    pass


class StoreUncertain(Exception):
    pass


class StoreReadError(Exception):
    pass


class PublicationError(Exception):
    pass


def dynamodb_client_config():
    # No SDK retry can turn a previously committed claim into a fresh permit.
    return {"connect_timeout": 3, "read_timeout": 10,
            "retries": {"mode": "standard", "total_max_attempts": 1}}


def _plain(value):
    if isinstance(value, Decimal):
        require(value == value.to_integral_value(), "NON_INTEGER_RECORD_NUMBER")
        return int(value)
    if isinstance(value, dict):
        return {key: _plain(entry) for key, entry in value.items()}
    if isinstance(value, list):
        return [_plain(entry) for entry in value]
    return value


class DynamoStore:
    """Low-level DynamoDB adapter. No client/credential creation or outer retry."""

    def __init__(self, client, table_arn):
        from boto3.dynamodb.types import TypeDeserializer, TypeSerializer

        require(client.meta.config.retries.get("total_max_attempts") == 1,
                "DYNAMODB_RETRIES_MUST_BE_DISABLED")
        require(client.meta.region_name == table_arn.split(":")[3], "CLIENT_REGION_MISMATCH")
        self.client = client
        self.table_arn = table_arn
        self.serialize = TypeSerializer().serialize
        self.deserialize = TypeDeserializer().deserialize

    def identity(self):
        """Read the coordination table incarnation; never initialize restored history."""
        try:
            table = self.client.describe_table(TableName=self.table_arn)["Table"]
            require(table["TableStatus"] == "ACTIVE", "TABLE_NOT_ACTIVE")
            return {"table_arn": table["TableArn"], "table_id": table["TableId"],
                    "restored": bool(table.get("RestoreSummary"))}
        except Exception as error:
            raise StoreReadError("TABLE_IDENTITY_UNAVAILABLE") from error

    def read(self, keys):
        try:
            response = self.client.transact_get_items(TransactItems=[
                {"Get": {"TableName": self.table_arn, "Key": {"pk": {"S": key}}}}
                for key in keys
            ])
            require(len(response["Responses"]) == len(keys), "INVALID_SNAPSHOT")
            return [
                _plain({key: self.deserialize(value) for key, value in entry["Item"].items()})
                if entry.get("Item") else None for entry in response["Responses"]
            ]
        except Exception as error:
            raise StoreReadError("SNAPSHOT_UNAVAILABLE") from error

    def commit(self, before, after, checks=()):
        transactions = []
        for previous, following in zip(before, after, strict=True):
            names = {"#pk": "pk"}
            put = {
                "TableName": self.table_arn,
                "Item": {key: self.serialize(value) for key, value in following.items()},
                "ExpressionAttributeNames": names,
            }
            if previous is None:
                put["ConditionExpression"] = "attribute_not_exists(#pk)"
            else:
                # Compare the complete known record, including null owner/claim
                # fields. Every transition is conditional; there is no unlock
                # write detached from the operation it is closing.
                values = {}
                conditions = ["attribute_exists(#pk)"]
                for index, (key, value) in enumerate(sorted(previous.items())):
                    names[f"#f{index}"] = key
                    values[f":v{index}"] = self.serialize(value)
                    conditions.append(f"#f{index} = :v{index}")
                put["ConditionExpression"] = " AND ".join(conditions)
                put["ExpressionAttributeValues"] = values
            transactions.append({"Put": put})
        transactions.extend(checks)
        # Never split a release's affected scopes into independently committed batches.
        try:
            response = self.client.transact_write_items(
                TransactItems=transactions,
                # Fresh per submission; never a deterministic operation/run token.
                ClientRequestToken=str(uuid.uuid4()),
            )
        except Exception as error:
            response = getattr(error, "response", None) or {}
            metadata = response.get("ResponseMetadata", {})
            code = response.get("Error", {}).get("Code")
            if metadata.get("RetryAttempts", 0) == 0 and code in {
                "TransactionCanceledException", "ConditionalCheckFailedException",
                "AccessDeniedException", "ValidationException", "ResourceNotFoundException",
            }:
                raise StoreRejected(code) from error
            raise StoreUncertain("WRITE_ACKNOWLEDGEMENT_UNKNOWN") from error
        metadata = response.get("ResponseMetadata", {})
        if metadata.get("HTTPStatusCode") != 200 or metadata.get("RetryAttempts") != 0:
            raise StoreUncertain("WRITE_ACKNOWLEDGEMENT_UNKNOWN")


class SsmPublicationReader:
    def __init__(self, client):
        self.client = client

    def __call__(self, name):
        try:
            return self.client.get_parameter(Name=name, WithDecryption=False)["Parameter"]
        except Exception as error:
            raise PublicationError("PUBLICATION_UNAVAILABLE") from error


class MemoryStore:
    """Atomic in-memory fixture store; never an authoritative coordination store."""

    def __init__(self, records=()):
        self.records = {}
        self.lock = RLock()
        for record in records:
            require(record["pk"] not in self.records, "DUPLICATE_RECORD")
            self.records[record["pk"]] = deepcopy(record)

    def read(self, keys):
        with self.lock:
            return [deepcopy(self.records.get(key)) for key in keys]

    def commit(self, before, after, checks=()):
        require(not checks, "MEMORY_STORE_CANNOT_EVALUATE_EXTERNAL_CONDITIONS")
        with self.lock:
            if any(self.records.get(record["pk"]) != prior
                   for prior, record in zip(before, after, strict=True)):
                raise StoreRejected("CONDITION_FAILED")
            self.records.update({record["pk"]: deepcopy(record) for record in after})


class Coordinator:
    def __init__(self, store, context, publication_reader, *, clock=None, job_reader=None,
                 table_identity_reader=None):
        self.store = store
        self.job_reader = job_reader
        self.table_identity_reader = table_identity_reader or getattr(store, "identity", None)
        self.context = deepcopy(context)
        self.scope = self.context.scope
        self.publication_reader = publication_reader
        self.clock = clock or (lambda: datetime.now(timezone.utc).isoformat())
        require(set(self.scope) == {"table_arn", "account_id", "region", "environment"}, "INVALID_SCOPE")
        require(all(text(value) for value in self.scope.values()), "INVALID_SCOPE")
        arn = self.scope["table_arn"].split(":", 5)
        require(len(arn) == 6 and arn[0] == "arn" and arn[2] == "dynamodb"
                and arn[3:5] == [self.scope["region"], self.scope["account_id"]]
                and arn[5].startswith("table/"), "INVALID_SCOPE")
        name = self.context.parameter_name
        require(text(name) and name.startswith("/") and not any(c in name for c in "*?:$"),
                "INVALID_PARAMETER_PATH")
        self.parameter_arn = f"arn:{arn[1]}:ssm:{arn[3]}:{arn[4]}:parameter{name}"
        if isinstance(store, DynamoStore):
            require(store.table_arn == self.scope["table_arn"], "STORE_SCOPE_MISMATCH")

    def _publication(self, value):
        require(isinstance(value, dict) and set(value) == {
            "name", "arn", "version", "foundation_revision", "raw_value_sha256", "terraform_value_sha256",
        }, "INVALID_PUBLICATION")
        require(value["name"] == self.context.parameter_name and value["arn"] == self.parameter_arn
                and integer(value["version"], 1) and is_digest(value["foundation_revision"], 40)
                and is_digest(value["raw_value_sha256"]) and is_digest(value["terraform_value_sha256"]),
                "INVALID_PUBLICATION")

    def _current_publication(self):
        try:
            value = self.publication_reader(self.context.parameter_name)
            require(value["Name"] == self.context.parameter_name and value["ARN"] == self.parameter_arn
                    and value["Type"] == "String" and integer(value["Version"], 1), "INVALID_PUBLICATION")
            raw = value["Value"]
            document = read_json(raw)
            require(type(document.get("schema_version")) is int and document["schema_version"] == 1
                    and all(document[key] == self.scope[key] for key in ("account_id", "region", "environment"))
                    and is_digest(document["foundation_revision"], 40), "INVALID_PUBLICATION")
            return {
                "name": value["Name"], "arn": value["ARN"], "version": value["Version"],
                "foundation_revision": document["foundation_revision"],
                "raw_value_sha256": hashlib.sha256(raw.encode("utf-8")).hexdigest(),
                "terraform_value_sha256": hashlib.sha256(unicodedata.normalize("NFC", raw).encode("utf-8")).hexdigest(),
            }
        except Exception as error:
            raise PublicationError("PUBLICATION_UNAVAILABLE_OR_INVALID") from error

    def _reference(self, value):
        require(isinstance(value, dict) and set(value) == {"uri", "sha256"}
                and text(value["uri"]) and is_digest(value["sha256"]), "INVALID_EVIDENCE_REFERENCE")

    def _evidence(self, value):
        # Persist only the decision and its evidence reference, never arbitrary
        # plan contents, acceptance logs, credentials or application data.
        fields = {
            "bootstrap": {"kind", "reference", "scope"},
            "execution": {"kind", "reference", "operation_id", "binding_sha256",
                          "execution_claim_id", "executor", "execution_status",
                          "terraform_exit_code", "acceptance"},
            "release-acceptance": {"kind", "reference", "operation_id", "binding_sha256",
                                   "execution_claim_id", "stages_sha256", "acceptance"},
            "recovery": {"kind", "reference", "operation_id", "binding_sha256",
                         "executor_fenced", "effects_reconciled", "foundation_disposition"},
        }
        require(isinstance(value, dict) and value.get("kind") in fields, "INVALID_EVIDENCE")
        expected = fields[value["kind"]]
        require(set(value) == expected or (value["kind"] == "execution"
                and set(value) == expected | {"publication"}), "INVALID_EVIDENCE")
        self._reference(value["reference"])
        if "publication" in value:
            self._publication(value["publication"])

    def _binding(self, binding):
        require(isinstance(binding, dict) and set(binding) - ({"jobs", "lifecycle"} if binding.get("schema_version") == 3 else {"jobs"}) == {
            "schema_version", "scope", "kind", "mode", "target_id", "backend",
            "executor", "source_revision", "approval", "artifact", "foundation",
        }, "INVALID_BINDING")
        require(type(binding["schema_version"]) is int and binding["schema_version"] in {1, 2, 3}
                and binding["scope"] == self.scope and binding["kind"] in {"application", "foundation"}
                and binding["mode"] in {"apply", "destroy"} and text(binding["target_id"])
                and is_digest(binding["source_revision"], 40), "INVALID_BINDING")
        if binding["schema_version"] in {2, 3}:
            from job_release import validate
            validate(binding["jobs"], self.scope)
        else:
            require("jobs" not in binding, "INVALID_LEGACY_BINDING")
        backend = binding["backend"]
        require(isinstance(backend, dict) and set(backend) == {"bucket", "key", "region", "workspace"}
                and all(text(entry) for entry in backend.values()) and backend["workspace"] == "default",
                "INVALID_BACKEND_BINDING")
        executor = binding["executor"]
        require(isinstance(executor, dict) and set(executor) == {
            "repository", "workflow_ref", "workflow_sha", "run_id", "run_attempt", "job",
        } and all(text(executor[key]) for key in ("repository", "workflow_ref", "run_id", "job"))
                and integer(executor["run_attempt"], 1) and is_digest(executor["workflow_sha"], 40),
                "INVALID_EXECUTOR_BINDING")
        if executor["job"] in STAGE_JOBS:
            require(binding["schema_version"] == 2 and binding["kind"] == "application"
                    and binding["mode"] == "apply" and executor["run_attempt"] == 1
                    and len(binding["jobs"]) == 1 and binding["jobs"][0]["mode"] == "DRAINED"
                    and binding["jobs"][0]["target_id"] == binding["target_id"], "INVALID_STAGE_BINDING")
        self._reference(binding["approval"])
        artifact = binding["artifact"]
        require(isinstance(artifact, dict) and set(artifact) == {
            "bucket", "key", "version_id", "bundle_sha256", "plan_sha256",
        } and all(text(artifact[key]) for key in ("bucket", "key", "version_id"))
                and artifact["version_id"] != "null" and is_digest(artifact["bundle_sha256"])
                and is_digest(artifact["plan_sha256"]), "INVALID_ARTIFACT_BINDING")
        if binding["kind"] == "application" and binding["schema_version"] != 3:
            require(isinstance(binding["foundation"], dict)
                    and set(binding["foundation"]) == {"eligibility_epoch", "publication"}
                    and integer(binding["foundation"]["eligibility_epoch"], 1), "INVALID_FOUNDATION_BINDING")
            self._publication(binding["foundation"]["publication"])
        else:
            require(binding["foundation"] is None, "INVALID_FOUNDATION_BINDING")

    def _environment(self, record):
        require(set(record) - {"job_execution_claims"} == ENVIRONMENT_FIELDS | ({"active_lifecycle_id"} if record.get("schema_version") == 2 else set())
                and record["pk"] == "ENVIRONMENT"
                and type(record["schema_version"]) is int and record["schema_version"] in {1, 2}
                and record["scope"] == self.scope and integer(record["revision"])
                and integer(record["eligibility_epoch"]) and text(record["updated_at"])
                and (record["active_operation_id"] is None or is_digest(record["active_operation_id"])),
                "INVALID_ENVIRONMENT_RECORD")
        claims = record.get("job_execution_claims", {})
        require(isinstance(claims, dict) and all(text(app) and is_digest(operation_id)
                for app, operation_id in claims.items()), "INVALID_JOB_EXECUTION_CLAIMS")
        if record["schema_version"] == 2:
            owner = record["active_lifecycle_id"]
            require(owner is None or (is_digest(owner) and record["eligibility"] == "BLOCKED"),
                    "INVALID_LIFECYCLE_OWNERSHIP")
        require(record["eligibility"] in {"BLOCKED", "ELIGIBLE"}, "INVALID_ENVIRONMENT_RECORD")
        if record["eligibility"] == "ELIGIBLE":
            require(record["eligibility_epoch"] > 0, "INVALID_ENVIRONMENT_RECORD")
            self._publication(record["publication"])
        else:
            require(record["publication"] is None, "INVALID_ENVIRONMENT_RECORD")

    def _acceptance(self, decision, operation):
        self._evidence(decision)
        stages = {"registration": operation["registration"], "promotion": operation["evidence"]}
        receipts = [operation] if stages["registration"] is None else [stages["registration"], operation]
        require(operation["binding"]["executor"]["job"] == "promote-launcher"
                and decision["kind"] == "release-acceptance" and decision["acceptance"] == "PASSED"
                and decision["operation_id"] == operation["operation_id"]
                and decision["binding_sha256"] == operation["binding_sha256"]
                and decision["execution_claim_id"] == operation["execution_claim_id"]
                and decision["stages_sha256"] == digest(stages)
                and all(decision["reference"]["sha256"] not in {
                    stage["evidence"]["reference"]["sha256"], stage["binding"]["approval"]["sha256"]
                } for stage in receipts),
                "INVALID_RELEASE_ACCEPTANCE")

    def _operation(self, record, identifier):
        # Lifecycle operations use their own validator and cannot be mutated by legacy paths.
        require(record.get("schema_version") != 2, "LIFECYCLE_OPERATION_REQUIRES_LIFECYCLE_CONTEXT")
        staged = record.get("schema_version") == STAGED_OPERATION_SCHEMA
        fields = OPERATION_FIELDS | {"registration", "release_acceptance"} if staged else OPERATION_FIELDS
        require(set(record) == fields and type(record["schema_version"]) is int
                and record["schema_version"] in {1, STAGED_OPERATION_SCHEMA} and record["operation_id"] == identifier
                and record["pk"] == f"OPERATION#{identifier}", "INVALID_OPERATION_RECORD")
        self._binding(record["binding"])
        require(staged == (record["binding"]["executor"]["job"] in STAGE_JOBS), "INVALID_STAGE_RECORD")
        require(operation_id(record["binding"]) == identifier
                and digest(record["binding"]) == record["binding_sha256"]
                and (record["state"] in STATES or (staged and record["state"] == "STAGE_SUCCEEDED"))
                and text(record["created_at"]) and text(record["updated_at"]),
                "INVALID_OPERATION_RECORD")
        claim = record["execution_claim_id"]
        require(claim is None or (text(claim) and str(uuid.UUID(claim)) == claim), "INVALID_CLAIM_ID")
        if record["state"] == "RESERVED":
            require(claim is None and record["outcome"] is None and record["evidence"] is None,
                    "INVALID_OPERATION_RECORD")
        elif record["state"] in {"EXECUTION_CLAIMED", "RECOVERY_REQUIRED", "STAGE_SUCCEEDED"}:
            require(claim is not None and record["outcome"] is None, "INVALID_OPERATION_RECORD")
            require(record["state"] != "EXECUTION_CLAIMED" or record["evidence"] is None,
                    "INVALID_OPERATION_RECORD")
            require(record["state"] == "EXECUTION_CLAIMED" or isinstance(record["evidence"], dict),
                    "INVALID_OPERATION_RECORD")
        else:
            require(record["outcome"] in {"SUCCEEDED", "CANCELLED_BEFORE_EXECUTION", "RECOVERED"},
                    "INVALID_OPERATION_RECORD")
            require(record["outcome"] != "SUCCEEDED" or claim is not None, "INVALID_OPERATION_RECORD")
            require(record["outcome"] != "CANCELLED_BEFORE_EXECUTION" or
                    (claim is None and record["evidence"] is None), "INVALID_OPERATION_RECORD")
            require(record["outcome"] == "CANCELLED_BEFORE_EXECUTION" or isinstance(record["evidence"], dict),
                    "INVALID_OPERATION_RECORD")
        if record["evidence"] is not None:
            evidence = record["evidence"]
            self._evidence(evidence)
            require(evidence["operation_id"] == identifier
                    and evidence["binding_sha256"] == record["binding_sha256"], "INVALID_OPERATION_RECORD")
            if record["outcome"] == "RECOVERED":
                require(evidence["kind"] == "recovery", "INVALID_OPERATION_RECORD")
            else:
                require(evidence["kind"] == "execution" and evidence["execution_claim_id"] == claim
                        and evidence["executor"] == record["binding"]["executor"], "INVALID_OPERATION_RECORD")
        if staged:
            if record["registration"] is not None:
                prior = record["registration"]
                # At most one predecessor. Preserve its complete reviewed
                # binding and execution receipt when issuing the second claim.
                require(isinstance(prior, dict) and prior["registration"] is None and claim is not None
                        and prior["execution_claim_id"] != claim, "INVALID_REGISTRATION_RECEIPT")
                self._operation(prior, identifier)
                _next_stage(prior, record["binding"])
            if record["state"] == "STAGE_SUCCEEDED" or record["outcome"] == "SUCCEEDED":
                require(_successful(record["evidence"]), "INVALID_STAGE_SUCCESS")
            if record["outcome"] == "SUCCEEDED":
                self._acceptance(record["release_acceptance"], record)
            else:
                require(record["release_acceptance"] is None, "PREMATURE_RELEASE_ACCEPTANCE")

    def _snapshot(self, identifier):
        keys = ["ENVIRONMENT"] + ([f"OPERATION#{identifier}"] if identifier else [])
        records = self.store.read(keys)
        require(len(records) == len(keys), "INVALID_SNAPSHOT")
        environment, operation = records[0], records[1] if identifier else None
        if environment is not None:
            self._environment(environment)
        if operation is not None:
            self._operation(operation, identifier)
            require(environment is not None, "MISSING_ENVIRONMENT_HISTORY")
            require(operation["state"] == "COMPLETED" or environment["active_operation_id"] == identifier,
                    "INCONSISTENT_OWNERSHIP")
            if operation["schema_version"] == STAGED_OPERATION_SCHEMA and operation["state"] not in {"RESERVED", "COMPLETED"}:
                app = operation["binding"]["jobs"][0]["scope"]["application_id"]
                require(environment.get("job_execution_claims", {}).get(app) == identifier, "STAGE_NOT_CURRENT")
        if environment is not None and identifier is not None and identifier == environment["active_operation_id"]:
            require(operation is not None and operation["state"] != "COMPLETED", "INCONSISTENT_OWNERSHIP")
        return environment, operation

    def _application_eligible(self, environment, binding):
        expected = binding["foundation"]
        return (environment["eligibility"] == "ELIGIBLE"
                and environment["eligibility_epoch"] == expected["eligibility_epoch"]
                and environment["publication"] == expected["publication"])

    def _result(self, command, status, reason, identifier=None, operation=None, environment=None):
        result = {"schema_version": 1, "command": command, "status": status, "reason": reason,
                  "operation_id": identifier if is_digest(identifier) else None,
                  "execution_allowed": status == "EXECUTION_GRANTED"}
        if operation:
            result.update(state=operation["state"], execution_claim_id=operation["execution_claim_id"],
                          binding_sha256=operation["binding_sha256"], outcome=operation["outcome"])
        if environment:
            result.update(eligibility=environment["eligibility"],
                          eligibility_epoch=environment["eligibility_epoch"],
                          environment_revision=environment["revision"],
                          active_operation_id=environment["active_operation_id"])
        return result

    def execute(self, command, *, binding=None, evidence=None, execution_claim_id=None, identifier=None):
        if (command in {"begin-lifecycle", "cancel-lifecycle", "complete-lifecycle"}
                or self.context.lifecycle_binding is not None
                or (isinstance(binding, dict) and binding.get("schema_version") == 3)):
            if command in STAGE_COMMANDS:
                return self._result(command, "REJECTED", "STAGE_REQUIRES_APPLICATION")
            from lifecycle_records import LifecycleCoordinator
            return LifecycleCoordinator(self).execute(command, binding=binding, evidence=evidence,
                                                      execution_claim_id=execution_claim_id, identifier=identifier)
        try:
            require(command in COMMANDS, "UNKNOWN_COMMAND")
            if command not in self.context.permitted_commands:
                return self._result(command, "REJECTED", "COMMAND_NOT_AUTHORIZED")
            if command not in {"status", "initialize-blocked"}:
                self._binding(binding)
                require(binding == self.context.binding, "BINDING_NOT_APPROVED")
                if command in {"reserve", "claim-execution"} and binding["schema_version"] != 2:
                    return self._result(command, "REJECTED", "JOB_REQUIREMENTS_REQUIRED")
                computed = operation_id(binding)
                require(identifier is None or identifier == computed, "OPERATION_ID_MISMATCH")
                identifier = computed
            require(identifier is None or is_digest(identifier), "INVALID_OPERATION_ID")
            if command in {"initialize-blocked", "record-outcome", "resolve", "accept-release"}:
                require(isinstance(evidence, dict) and evidence == self.context.evidence,
                        "EVIDENCE_NOT_VERIFIED")
                self._evidence(evidence)
            environment, operation = self._snapshot(identifier)
            result = lambda status, reason: self._result(command, status, reason, identifier, operation, environment)
            if environment is not None and environment.get("active_lifecycle_id") is not None:
                if command == "status":
                    from lifecycle_records import LifecycleCoordinator
                    return LifecycleCoordinator(self).execute(command, identifier=identifier)
                return result("REJECTED", "LIFECYCLE_OWNS_ENVIRONMENT")
            if command == "status":
                observed = result("OBSERVED", "UNINITIALIZED" if environment is None else "SNAPSHOT")
                if environment is not None:
                    # Read-only planning context; neither publication nor epoch
                    # constitutes an execution grant.
                    observed["scope"] = deepcopy(environment["scope"])
                    observed["publication"] = deepcopy(environment["publication"])
                return observed
            expected = self.context.expected_snapshot_sha256
            staged = operation is not None and operation["schema_version"] == STAGED_OPERATION_SCHEMA
            if command in STAGE_COMMANDS or (command == "resolve" and staged):
                require(is_digest(expected), "STAGE_REVIEW_REQUIRED")
            if expected is not None:
                require(is_digest(expected), "INVALID_REVIEWED_SNAPSHOT")
                if digest({"environment": environment, "operation": operation}) != expected:
                    return result("REJECTED", "REVIEWED_SNAPSHOT_CHANGED")
            if command == "initialize-blocked":
                require(evidence["kind"] == "bootstrap" and evidence["scope"] == self.scope,
                        "INVALID_BOOTSTRAP_EVIDENCE")
                if environment:
                    return result("ALREADY_RECORDED", "ENVIRONMENT_EXISTS")
                updated = {"pk": "ENVIRONMENT", "schema_version": 1, "scope": self.scope,
                           "revision": 0, "eligibility": "BLOCKED", "eligibility_epoch": 0,
                           "publication": None, "active_operation_id": None, "updated_at": self.clock()}
                return self._commit(command, identifier, [None], [updated], None)
            if environment is None:
                return result("REJECTED", "UNINITIALIZED")
            if operation is not None and command != "claim-stage" and operation["binding"] != binding:
                return result("REJECTED", "BINDING_CONFLICT")
            if command == "reserve":
                if operation:
                    return result("ALREADY_RECORDED", "OPERATION_EXISTS")
                if environment["active_operation_id"] is not None:
                    return result("REJECTED", "ENVIRONMENT_BUSY")
                if binding["kind"] == "application" and not self._application_eligible(environment, binding):
                    return result("REJECTED", "FOUNDATION_NOT_ELIGIBLE")
                updated = deepcopy(environment)
                if binding["kind"] == "foundation":
                    self._block(updated)
                updated["active_operation_id"] = identifier
                now = self.clock()
                created = {"pk": f"OPERATION#{identifier}", "schema_version": 1,
                           "operation_id": identifier, "binding": deepcopy(binding),
                           "binding_sha256": digest(binding), "state": "RESERVED",
                           "execution_claim_id": None, "outcome": None, "evidence": None,
                           "created_at": now, "updated_at": now}
                if binding["executor"]["job"] in STAGE_JOBS:
                    created.update(schema_version=STAGED_OPERATION_SCHEMA, registration=None, release_acceptance=None)
                return self._commit(command, identifier, [environment, None], [updated, created], created)
            if operation is None:
                return result("REJECTED", "OPERATION_NOT_FOUND")
            if command == "claim-execution" and operation["state"] != "RESERVED":
                return result("ALREADY_RECORDED", "EXECUTION_NOT_FRESH")
            if command == "cancel-before-execution" and operation["state"] == "COMPLETED":
                return result("ALREADY_RECORDED" if operation["outcome"] == "CANCELLED_BEFORE_EXECUTION"
                              else "REJECTED", "OPERATION_COMPLETED")
            if command in {"record-outcome", "resolve"}:
                require(evidence["operation_id"] == identifier
                        and evidence["binding_sha256"] == operation["binding_sha256"], "EVIDENCE_BINDING_MISMATCH")
                if operation["state"] == "COMPLETED":
                    return result("ALREADY_RECORDED" if operation["evidence"] == evidence else "REJECTED",
                                  "OUTCOME_ALREADY_RECORDED" if operation["evidence"] == evidence else "OUTCOME_CONFLICT")
            if environment["active_operation_id"] != identifier:
                return result("REJECTED", "NOT_OWNER")
            updated, changed = deepcopy(environment), deepcopy(operation)
            if command in STAGE_COMMANDS:
                require(staged and operation["state"] == "STAGE_SUCCEEDED"
                        and execution_claim_id == operation["execution_claim_id"], "STAGE_NOT_CURRENT")
                if command == "claim-stage":
                    _next_stage(operation, binding)
                    changed.update(registration=deepcopy(operation), binding=deepcopy(binding),
                                   binding_sha256=digest(binding), state="EXECUTION_CLAIMED",
                                   execution_claim_id=str(uuid.uuid4()), evidence=None)
                else:
                    self._acceptance(evidence, operation)
                    changed.update(state="COMPLETED", outcome="SUCCEEDED", release_acceptance=deepcopy(evidence))
                    updated["active_operation_id"] = None
            elif command == "claim-execution":
                if binding["kind"] == "application":
                    if not self._application_eligible(environment, binding):
                        return result("REJECTED", "FOUNDATION_NOT_ELIGIBLE")
                    if self._current_publication() != binding["foundation"]["publication"]:
                        return result("REJECTED", "PUBLICATION_CHANGED")
                else:
                    require(environment["eligibility"] == "BLOCKED", "FOUNDATION_MUTATION_NOT_BLOCKED")
                changed.update(state="EXECUTION_CLAIMED", execution_claim_id=str(uuid.uuid4()))
                # Claim and supersession commit together, before effects are
                # possible. Recovery cannot resurrect a previously accepted
                # deployment. Unrelated applications retain their own history.
                if binding["kind"] == "application" and binding["jobs"]:
                    claims = updated.setdefault("job_execution_claims", {})
                    for proof in binding["jobs"]:
                        claims[proof["scope"]["application_id"]] = identifier
            elif command == "cancel-before-execution":
                if operation["state"] != "RESERVED":
                    return result("REJECTED", "EXECUTION_MAY_HAVE_STARTED")
                changed.update(state="COMPLETED", outcome="CANCELLED_BEFORE_EXECUTION")
                updated["active_operation_id"] = None
            elif command == "record-outcome":
                if operation["state"] == "STAGE_SUCCEEDED":
                    if operation["evidence"] == evidence and operation["execution_claim_id"] == execution_claim_id:
                        return result("ALREADY_RECORDED", "STAGE_SUCCEEDED")
                    return result("REJECTED", "OUTCOME_CONFLICT")
                if operation["state"] == "RECOVERY_REQUIRED" and operation["evidence"] == evidence:
                    return result("ALREADY_RECORDED", "RECOVERY_REQUIRED")
                require(operation["state"] == "EXECUTION_CLAIMED", "RECOVERY_REQUIRED")
                require(execution_claim_id == operation["execution_claim_id"]
                        and evidence["execution_claim_id"] == execution_claim_id
                        and evidence["executor"] == binding["executor"] and evidence["kind"] == "execution",
                        "EXECUTOR_OR_CLAIM_MISMATCH")
                require(type(evidence["terraform_exit_code"]) is int or evidence["terraform_exit_code"] is None,
                        "INVALID_EXECUTION_EVIDENCE")
                require(evidence["execution_status"] in {"COMPLETED", "UNKNOWN"}
                        and evidence["acceptance"] in {"PASSED", "FAILED", "UNKNOWN"}, "INVALID_EXECUTION_EVIDENCE")
                changed["evidence"] = deepcopy(evidence)
                if not _successful(evidence):
                    changed["state"] = "RECOVERY_REQUIRED"
                elif staged:
                    changed["state"] = "STAGE_SUCCEEDED"
                else:
                    if binding["kind"] == "foundation":
                        require(environment["eligibility"] == "BLOCKED", "FOUNDATION_MUTATION_NOT_BLOCKED")
                        if binding["mode"] == "apply":
                            publication = evidence["publication"]
                            self._publication(publication)
                            require(publication["foundation_revision"] == binding["source_revision"], "FOUNDATION_SOURCE_MISMATCH")
                            if self._current_publication() != publication:
                                return result("REJECTED", "PUBLICATION_CHANGED")
                            updated.update(eligibility="ELIGIBLE", publication=deepcopy(publication),
                                           eligibility_epoch=environment["eligibility_epoch"] + 1)
                    elif not self._application_eligible(environment, binding):
                        return result("REJECTED", "FOUNDATION_NOT_ELIGIBLE")
                    changed.update(state="COMPLETED", outcome="SUCCEEDED")
                    updated["active_operation_id"] = None
            elif command == "resolve":
                if staged:
                    require(operation["state"] in {"EXECUTION_CLAIMED", "RECOVERY_REQUIRED", "STAGE_SUCCEEDED"},
                            "STAGE_NOT_CLAIMED")
                require(evidence["kind"] == "recovery" and evidence["executor_fenced"] is True
                        and evidence["effects_reconciled"] is True, "RECOVERY_NOT_ESTABLISHED")
                disposition = evidence["foundation_disposition"]
                require(disposition in {"BLOCK", "PRESERVE"}, "INVALID_RECOVERY_DISPOSITION")
                if binding["kind"] == "foundation":
                    require(disposition == "BLOCK", "FOUNDATION_REQUIRES_REQUALIFICATION")
                if disposition == "BLOCK":
                    self._block(updated)
                elif not self._application_eligible(environment, binding) or self._current_publication() != environment["publication"]:
                    return result("REJECTED", "FOUNDATION_NOT_ELIGIBLE")
                changed.update(state="COMPLETED", outcome="RECOVERED", evidence=deepcopy(evidence))
                updated["active_operation_id"] = None
            if staged and (command in STAGE_COMMANDS or changed["state"] == "STAGE_SUCCEEDED"):
                if not self._application_eligible(environment, binding):
                    return result("REJECTED", "FOUNDATION_NOT_ELIGIBLE")
                if self._current_publication() != binding["foundation"]["publication"]:
                    return result("REJECTED", "PUBLICATION_CHANGED")
            return self._commit(command, identifier, [environment, operation], [updated, changed], changed)
        except StoreReadError:
            return self._result(command, "ERROR", "SNAPSHOT_UNAVAILABLE", identifier)
        except PublicationError:
            return self._result(command, "ERROR", "PUBLICATION_UNAVAILABLE_OR_INVALID", identifier)
        except (ValueError, TypeError, KeyError, AttributeError, OverflowError):
            # Never echo caller data, exception text, records or AWS messages.
            return self._result(command, "ERROR", "INVALID_INPUT_OR_RECORD", identifier)

    def _block(self, environment):
        environment.pop("job_execution_claims", None)
        environment.update(eligibility="BLOCKED", publication=None,
                           eligibility_epoch=environment["eligibility_epoch"] + 1)

    def _commit(self, command, identifier, before, after, operation):
        now = self.clock()
        if before[0] is not None:
            after[0]["revision"] = before[0]["revision"] + 1
        after[0]["updated_at"] = now
        if operation:
            operation["updated_at"] = now
        try:
            checks = []
            check_jobs = (command in {"reserve", "claim-execution", "claim-stage", "accept-release"}
                          or (command == "record-outcome" and operation["state"] == "STAGE_SUCCEEDED"))
            if check_jobs and operation["binding"]["jobs"]:
                require(self.job_reader is not None, "LIVE_JOB_READER_REQUIRED")
                try:
                    checks = self.job_reader(operation["binding"]["jobs"])
                    if operation["schema_version"] == STAGED_OPERATION_SCHEMA:
                        require(len(checks) == 2, "DRAIN_CONDITIONS_REQUIRED")
                except ValueError:
                    return self._result(command, "REJECTED", "JOB_PRECONDITIONS_NOT_SATISFIED", identifier)
            if checks:
                self.store.commit(before, after, checks)
            else:
                self.store.commit(before, after)
        except StoreUncertain:
            return self._result(command, "UNCERTAIN", "WRITE_ACKNOWLEDGEMENT_UNKNOWN", identifier)
        except StoreRejected as error:
            # A race is not retried and a lookup can never promote a claim into
            # a grant. A later command can inspect the durable state explicitly.
            if str(error) in {"AccessDeniedException", "ValidationException", "ResourceNotFoundException"}:
                return self._result(command, "ERROR", "STORE_WRITE_REJECTED", identifier)
            return self._result(command, "REJECTED", "CONDITIONAL_WRITE_REJECTED", identifier)
        status = "EXECUTION_GRANTED" if command in {"claim-execution", "claim-stage"} else "COMMITTED"
        return self._result(command, status, "FRESH_CLAIM_COMMITTED" if status == "EXECUTION_GRANTED"
                            else "TRANSITION_COMMITTED", identifier, operation, after[0])


def exit_code(result):
    if result["command"] in {"claim-execution", "claim-stage"}:
        return 0 if result["status"] == "EXECUTION_GRANTED" and result["execution_allowed"] else 1
    return 0 if result["status"] in {"COMMITTED", "ALREADY_RECORDED", "OBSERVED"} else 1


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=COMMANDS)
    parser.add_argument("--offline-fixture", type=Path, required=True,
                        help="Synthetic trusted context, request, records and SSM response; no AWS access")
    parser.add_argument("--records-output", type=Path,
                        help="Optional NEW file for the resulting synthetic records")
    args = parser.parse_args(argv)
    try:
        fixture = read_json(args.offline_fixture.read_text())
        trusted = fixture["trusted"]
        context = TrustedContext(trusted["scope"], trusted["parameter_name"],
                                 frozenset(trusted["permitted_commands"]), trusted.get("binding"),
                                 trusted.get("evidence"), trusted.get("expected_snapshot_sha256"),
                                 trusted.get("lifecycle_binding"))
        store = MemoryStore(fixture.get("records", []))
        coordinator = Coordinator(store, context, lambda _: fixture["publication"],
                                  table_identity_reader=lambda: fixture["table_identity"])
        result = coordinator.execute(args.command, **fixture.get("request", {}))
        if args.records_output:
            with args.records_output.open("x") as output:
                json.dump(list(store.records.values()), output, indent=2, ensure_ascii=False)
                output.write("\n")
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        result = {"schema_version": 1, "command": args.command, "status": "ERROR",
                  "reason": "INVALID_OFFLINE_FIXTURE_OR_OUTPUT", "operation_id": None,
                  "execution_allowed": False}
    result["offline_only"] = True
    print(json.dumps(result, sort_keys=True))
    return exit_code(result)


if __name__ == "__main__":
    sys.exit(main())

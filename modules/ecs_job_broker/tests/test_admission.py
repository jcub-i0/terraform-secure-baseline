"""Offline transaction contracts; no proof of DynamoDB execution or fencing."""

from copy import deepcopy
import hashlib
import json
import unittest

from boto3.dynamodb.types import TypeSerializer

from admission import (
    ExistingRequestDisposition as Disposition,
    InvalidLedgerRecord,
    _key,
    classify_existing_request,
    prepare_admission,
)
from catalog import load_catalog
from catalog_approval import verify_approval
from producer_authorization import UnauthorizedProducer
from request_schema import RejectedRequest


class AdmissionTests(unittest.TestCase):
    def setUp(self):
        cluster = "arn:aws:ecs:us-east-1:123456789012:cluster/shared"
        self.role_id = "AROAEXAMPLEORIGINAL001"
        job = {
            "binding": {
                "task_definition_arn": (
                    "arn:aws:ecs:us-east-1:123456789012:task-definition/archive:17"
                ),
                **{
                    f"{role}_role_arn": f"arn:aws:iam::123456789012:role/{role}"
                    for role in ("launcher", "execution", "task")
                },
            },
            "network": {
                "subnet_ids": ["subnet-1234abcd"],
                "security_group_ids": ["sg-1234abcd"],
                "assign_public_ip": "DISABLED",
            },
            "fargate": {
                "launch_type": "FARGATE", "platform_version": "1.4.0", "count": 1,
            },
            "execution_policy": {
                "max_active_executions": 1, "run_task_total_max_attempts": 1,
            },
        }
        self.document = {
            "schema_version": 1, "application_id": "example-app",
            "environment": "test", "admission_generation": "generation-001",
            "cluster_arn": cluster,
            "jobs": {"archive": job, "report": deepcopy(job)},
            "producers": [{
                "logical_producer_id": "nightly-producer",
                "role_ids": [self.role_id], "allowed_jobs": ["archive", "report"],
            }],
        }
        self.approvals = {
            "approved_cluster_arn": cluster,
            "approved_private_subnet_ids": frozenset({"subnet-1234abcd"}),
            "approved_security_groups_by_job": {
                key: frozenset({"sg-1234abcd"}) for key in ("archive", "report")
            },
        }
        self.body = {
            "schema_version": 2, "job_key": "archive",
            "request_key": "request-001", "admission_generation": "generation-001",
        }
        self.context = {
            "producer_role_id": self.role_id, "owner_invocation_id": "invocation-1",
            "gate_table_arn": "arn:aws:dynamodb:us-east-1:123456789012:table/gates",
            "ledger_table_arn": "arn:aws:dynamodb:us-east-1:123456789012:table/ledger",
        }

    def approval_items(self, document=None, raw=None):
        """Independent synthetic control records in DynamoDB wire format."""
        doc = self.document if document is None else document
        text = json.dumps(doc) if raw is None else raw
        scope = {k: doc[k] for k in ("application_id", "environment")}
        scope.update(account_id="123456789012", region="us-east-1")
        tables = {k: {"table_arn": self.context[k + "_table_arn"], "table_id": k + "-id"}
                  for k in ("gate", "ledger")}
        reference = {"uri": "s3://evidence/révision", "sha256": "a" * 64}
        binding = {
            "foundation": {"eligibility_epoch": 2, "publication": {
                "name": "/unit/test/contracts/foundation/v1",
                "arn": "arn:aws:ssm:us-east-1:123456789012:parameter/unit/test/contracts/foundation/v1",
                "version": 1, "foundation_revision": "a" * 40,
                "raw_value_sha256": "b" * 64, "terraform_value_sha256": "c" * 64,
            }},
            "deployment_operation_id": "a" * 64, "deployment_binding_sha256": "b" * 64,
            "application_target_sha256": "c" * 64, "promotion_sha256": "d" * 64,
            "deployment_workflow_sha": "e" * 40, "source_revision": "f" * 40,
            "package": {"bucket": "b", "key": "broker.zip", "version_id": "1", "sha256": "f" * 64},
            "admission_generation": doc["admission_generation"], "qualification_reference": reference,
            "catalog_sha256": hashlib.sha256(text.encode()).hexdigest(), "proof_sha256": "b" * 64,
        }
        common = {"schema_version": 1, "initialization_id": "c" * 64,
                  "execution_ledger_arn": self.context["ledger_table_arn"],
                  "admission_generation": binding["admission_generation"], "catalog_sha256": binding["catalog_sha256"]}
        gate = dict(common, pk=_key("gate", doc["application_id"], doc["environment"]),
                    record_type="GATE", state="OPEN", revision=3, closure=None,
                    approval_binding=binding, tables=tables, scope=scope, updated_at="synthetic",
                    last_decision={"decision_id": "d" * 64, "reference": reference})
        digest = hashlib.sha256(json.dumps(binding, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
        row = dict(common, pk="catalog:v1:current", record_type="APPROVED_CATALOG", state="APPROVED",
                   gate_revision=3, proof_sha256="b" * 64, approval_sha256=digest, catalog_json=text)
        return tuple(TypeSerializer().serialize(item)["M"] for item in (gate, row))

    def prepare(self, *, body=None, document=None, raw=None, **context):
        doc = self.document if document is None else document
        ctx = self.context | context
        gate, row = self.approval_items(doc, raw)
        approval = verify_approval(
            gate, row, gate_key=gate["pk"]["S"], gate_table_arn=ctx["gate_table_arn"],
            ledger_table_arn=ctx["ledger_table_arn"], application_id=doc["application_id"],
            environment=doc["environment"], catalog_approvals=self.approvals,
        )
        return prepare_admission(
            json.dumps(self.body if body is None else body), approval=approval,
            producer_role_id=ctx["producer_role_id"], owner_invocation_id=ctx["owner_invocation_id"],
        )

    @staticmethod
    def request_item(prepared):
        return prepared.transaction_request()["TransactItems"][1]["Put"]["Item"]

    @staticmethod
    def keys(prepared):
        result = []
        for wrapped in prepared.transaction_request()["TransactItems"]:
            action = next(iter(wrapped.values()))
            result.append(action.get("Key", action.get("Item"))["pk"]["S"])
        return result

    def test_transaction_reserves_all_five_records_with_fail_closed_conditions(self):
        prepared = self.prepare()
        transaction = prepared.transaction_request()
        actions = transaction["TransactItems"]
        self.assertEqual([list(action) for action in actions], [
            ["ConditionCheck"], ["Put"], ["Update"], ["Update"], ["ConditionCheck"],
        ])
        self.assertEqual(self.keys(prepared), [
            "gate:v1:c25d7c931854b79548ce28775a893df3ab15f601b01307cc4d65efc47d2f3c6d",
            "request:v1:3d2dd2214fdbb685d3cc5512bb81ac451b936fea84a9573bd41050aff9817a82",
            "slot:v1:6725f476c8e2fd97c8b0b8b3e0c015644c4d30b18ee708affcc742a8af579bd8",
            "accounting:v1:c25d7c931854b79548ce28775a893df3ab15f601b01307cc4d65efc47d2f3c6d",
            "catalog:v1:current",
        ])
        gate, request, slot, accounting, catalog = [next(iter(a.values())) for a in actions]
        self.assertEqual(gate["TableName"], self.context["gate_table_arn"])
        for action in (request, slot, accounting):
            self.assertEqual(action["TableName"], self.context["ledger_table_arn"])
        for check, item in zip((gate, catalog), self.approval_items(), strict=True):
            self.assertEqual(check["TableName"], self.context["gate_table_arn"])
            self.assertEqual(check["Key"], {"pk": item["pk"]})
            actual = {}
            for clause in check["ConditionExpression"].split(" AND "):
                name, value = clause.split(" = ")
                actual[check["ExpressionAttributeNames"][name]] = check["ExpressionAttributeValues"][value]
            self.assertEqual(actual, item)
        self.assertEqual(request["ConditionExpression"], "attribute_not_exists(#pk)")
        self.assertEqual(slot["ConditionExpression"],
                         "attribute_not_exists(#pk) OR "
                         "(#version = :version AND #kind = :kind AND #state = :free)")
        self.assertEqual(slot["ExpressionAttributeValues"][":free"], {"S": "FREE"})
        self.assertEqual(slot["ExpressionAttributeValues"][":occupied"],
                         {"S": "OCCUPIED"})
        self.assertEqual(slot["ExpressionAttributeValues"][":request"],
                         {"S": prepared.request_pk})
        self.assertEqual(slot["ExpressionAttributeValues"][":attempt"],
                         {"S": prepared.attempt_id})
        self.assertEqual(accounting["ConditionExpression"],
                         "attribute_exists(#pk) AND #version = :version "
                         "AND #kind = :kind AND #init = :init AND #scope = :scope "
                         "AND #pending >= :zero "
                         "AND #occupied >= #pending")
        for alias, name in ((":init", "initialization_id"), (":scope", "scope")):
            self.assertEqual(accounting["ExpressionAttributeValues"][alias], self.approval_items()[0][name])
        self.assertEqual(accounting["UpdateExpression"],
                         "ADD #pending :one, #occupied :one")
        self.assertEqual(accounting["ExpressionAttributeValues"][":one"], {"N": "1"})
        self.assertEqual(accounting["ExpressionAttributeValues"][":zero"], {"N": "0"})
        self.assertEqual(accounting["ExpressionAttributeNames"]["#pending"],
                         "unresolved_launches")
        self.assertEqual(accounting["ExpressionAttributeNames"]["#occupied"],
                         "occupied_slots")

    def test_request_persists_exact_launch_snapshot_and_exclusive_owner(self):
        prepared = self.prepare()
        item = self.request_item(prepared)
        job = self.document["jobs"]["archive"]
        intent = json.loads(item["intent_json"]["S"])
        run_task = json.loads(item["run_task_request_json"]["S"])
        self.assertEqual(run_task, {
            "cluster": self.document["cluster_arn"],
            "taskDefinition": job["binding"]["task_definition_arn"],
            "launchType": "FARGATE", "platformVersion": "1.4.0", "count": 1,
            "networkConfiguration": {"awsvpcConfiguration": {
                "subnets": ["subnet-1234abcd"], "securityGroups": ["sg-1234abcd"],
                "assignPublicIp": "DISABLED",
            }},
            "clientToken": prepared.attempt_id, "startedBy": prepared.attempt_id,
        })
        for role in ("launcher", "execution", "task"):
            self.assertEqual(intent[f"{role}_role_arn"],
                             job["binding"][f"{role}_role_arn"])
        self.assertEqual(intent["execution_policy"], job["execution_policy"])
        self.assertEqual(intent["run_task"],
                         {k: v for k, v in run_task.items() if k not in ("clientToken", "startedBy")})
        self.assertEqual(item["owner_invocation_id"], {"S": "invocation-1"})
        self.assertEqual(item["attempt_id"], {"S": prepared.attempt_id})
        self.assertEqual(item["status"], {"S": "REGISTERED"})
        self.assertEqual(prepared.transaction_request()["ClientRequestToken"],
                         prepared.attempt_id)
        self.assertEqual(prepared.request_pk,
                         "request:v1:3d2dd2214fdbb685d3cc5512bb81ac451b936fea84a9573bd41050aff9817a82")

    def test_catalog_digest_binds_the_exact_loaded_text(self):
        source = json.dumps(self.document)
        for text in (source, source + "\n"):
            with self.subTest(trailing_newline=text.endswith("\n")):
                catalog = load_catalog(text, **self.approvals)
                expected = hashlib.sha256(text.encode("utf-8")).hexdigest()
                self.assertEqual(catalog.source_sha256, expected)
                prepared = self.prepare(raw=text)
                gate = prepared.transaction_request()["TransactItems"][0]["ConditionCheck"]
                self.assertEqual(gate["ExpressionAttributeValues"][":catalog_sha256"], {"S": expected})
                self.assertEqual(self.request_item(prepared)["catalog_sha256"], {"S": expected})

    def test_retry_payload_is_stable_but_new_delivery_has_a_new_attempt(self):
        original = self.prepare()
        expected = original.transaction_request()
        modified = original.transaction_request()
        modified["TransactItems"].clear()
        self.assertEqual(original.transaction_request(), expected)
        redelivery = self.prepare(owner_invocation_id="invocation-2")
        self.assertNotEqual(original.attempt_id, redelivery.attempt_id)
        self.assertEqual(original.intent_json, redelivery.intent_json)
        self.assertEqual(original.request_pk, redelivery.request_pk)
        for candidate in (original, redelivery):
            self.assertEqual(classify_existing_request(candidate, self.request_item(original)),
                             Disposition.DUPLICATE)

    def test_generation_role_replacement_and_correlation_do_not_reset_history(self):
        original = self.prepare()
        record = self.request_item(original)
        untouched = deepcopy(record)
        document = deepcopy(self.document)
        document["admission_generation"] = "generation-002"
        replacement = "AROAEXAMPLEREPLACED001"
        document["producers"][0]["role_ids"] = [replacement]
        candidate = self.prepare(
            document=document, producer_role_id=replacement,
            body=self.body | {
                "admission_generation": "generation-002", "schedule_key": "nightly",
                "schedule_arn": "correlation-only", "scheduled_time": "2026-11-25T00:00:00Z",
            },
        )
        self.assertEqual(self.keys(candidate), self.keys(original))
        self.assertEqual(candidate.intent_json, original.intent_json)
        self.assertNotEqual(self.request_item(candidate)["catalog_sha256"], record["catalog_sha256"])
        self.assertEqual(classify_existing_request(candidate, record), Disposition.DUPLICATE)
        self.assertEqual(record, untouched)

    def test_changed_job_or_execution_intent_conflicts(self):
        original = self.prepare()
        candidates = [self.prepare(body=self.body | {"job_key": "report"})]
        for field, value in (
            ("task_definition_arn", "arn:aws:ecs:us-east-1:123456789012:task-definition/archive:18"),
            ("launcher_role_arn", "arn:aws:iam::123456789012:role/replacement-launcher"),
        ):
            document = deepcopy(self.document)
            document["jobs"]["archive"]["binding"][field] = value
            candidates.append(self.prepare(document=document))
        for candidate in candidates:
            with self.subTest(intent=candidate.intent_json):
                self.assertEqual(candidate.request_pk, original.request_pk)
                self.assertEqual(classify_existing_request(candidate, self.request_item(original)),
                                 Disposition.CONFLICT)

    def test_slot_and_accounting_scopes_are_independent_of_request_and_producer(self):
        original = self.prepare()
        changed_request = self.prepare(body=self.body | {"request_key": "request-002"})
        changed_job = self.prepare(body=self.body | {"job_key": "report"})
        document = deepcopy(self.document)
        document["producers"][0]["logical_producer_id"] = "another-producer"
        changed_producer = self.prepare(document=document)
        for candidate in (changed_request, changed_producer):
            self.assertNotEqual(self.keys(original)[1], self.keys(candidate)[1])
            self.assertEqual(self.keys(original)[2:], self.keys(candidate)[2:])
        self.assertNotEqual(self.keys(original)[2], self.keys(changed_job)[2])
        self.assertEqual(self.keys(original)[3], self.keys(changed_job)[3])
        for field in ("application_id", "environment"):
            document = deepcopy(self.document)
            document[field] = "other"
            # The fixed catalog key is local to its protected per-application gate table.
            self.assertTrue(set(self.keys(original)[:4]).isdisjoint(self.keys(self.prepare(document=document))[:4]))

    def test_resolution_denials_prevent_preparation(self):
        with self.assertRaises(UnauthorizedProducer):
            self.prepare(producer_role_id="AROAEXAMPLEUNKNOWN001")
        with self.assertRaises(RejectedRequest):
            self.prepare(body=self.body | {"admission_generation": "old-generation"})
        with self.assertRaises(RejectedRequest):
            self.prepare(body=self.body | {"overrides": {"command": ["other"]}})
        with self.assertRaises(ValueError):
            self.prepare(gate_table_arn=self.context["ledger_table_arn"])

    def test_absence_and_unexpected_records_never_become_admission(self):
        prepared = self.prepare()
        self.assertEqual(classify_existing_request(prepared, None), Disposition.ABSENT)
        for change in ({"pk": {"S": "wrong"}}, {"schema_version": {"N": "2"}},
                       {"record_type": {"S": "SLOT"}}, {"intent_json": None}):
            with self.subTest(change=change), self.assertRaises(InvalidLedgerRecord):
                classify_existing_request(prepared, self.request_item(prepared) | change)


if __name__ == "__main__":
    unittest.main()

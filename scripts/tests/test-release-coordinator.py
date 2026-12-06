#!/usr/bin/env python3
"""Offline release contracts: state transitions, races and real SDK request shapes.

MemoryStore does not simulate DynamoDB/IAM. Stubber uses dummy credentials and
intercepts every AWS operation; live service enforcement remains qualification.
"""

from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Barrier
import unittest

import boto3
from botocore.config import Config
from botocore.exceptions import ReadTimeoutError
from botocore.stub import ANY, Stubber

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/deployment"))
import release_coordinator as rc


SCOPE = {"table_arn": "arn:aws:dynamodb:us-east-1:123456789012:table/unit-dev-release-coordination",
         "account_id": "123456789012", "region": "us-east-1", "environment": "dev"}
PARAMETER = "/unit/dev/contracts/foundation/v1"
PARAMETER_ARN = "arn:aws:ssm:us-east-1:123456789012:parameter" + PARAMETER
DOCUMENT = {"schema_version": 1, "account_id": SCOPE["account_id"], "region": "us-east-1",
            "environment": "dev", "foundation_revision": "a" * 40}
VALUE = json.dumps(DOCUMENT)
PUBLICATION = {"name": PARAMETER, "arn": PARAMETER_ARN, "version": 7,
               "foundation_revision": "a" * 40,
               "raw_value_sha256": hashlib.sha256(VALUE.encode()).hexdigest(),
               "terraform_value_sha256": hashlib.sha256(VALUE.encode()).hexdigest()}
SSM = {"Name": PARAMETER, "ARN": PARAMETER_ARN, "Type": "String", "Version": 7, "Value": VALUE}
REFERENCE = {"uri": "protected://synthetic/evidence", "sha256": "b" * 64}
ACK = {"ResponseMetadata": {"HTTPStatusCode": 200, "RetryAttempts": 0}}


def environment():
    return {"pk": "ENVIRONMENT", "schema_version": 1, "scope": deepcopy(SCOPE), "revision": 10,
            "eligibility": "ELIGIBLE", "eligibility_epoch": 4, "publication": deepcopy(PUBLICATION),
            "active_operation_id": None, "updated_at": "2026-12-04T00:00:00+00:00"}


def binding(kind="application", run_id="100", mode="apply"):
    return {
        "schema_version": 2, "jobs": [], "scope": deepcopy(SCOPE), "kind": kind, "mode": mode,
        "target_id": "reports-dev" if kind == "application" else "foundation-dev",
        "backend": {"bucket": "unit-state", "key": f"{kind}.tfstate", "region": "us-east-1", "workspace": "default"},
        "executor": {"repository": "example/platform", "workflow_ref": "example/platform/.github/workflows/release.yml@refs/heads/main",
                     "workflow_sha": "c" * 40, "run_id": run_id, "run_attempt": 1, "job": "apply"},
        "source_revision": "a" * 40 if kind == "foundation" else "d" * 40,
        "approval": deepcopy(REFERENCE),
        "artifact": {"bucket": "unit-plans", "key": "plans/reports/100/bundle", "version_id": "version-1",
                     "bundle_sha256": "e" * 64, "plan_sha256": "f" * 64},
        "foundation": {"eligibility_epoch": 4, "publication": deepcopy(PUBLICATION)} if kind == "application" else None,
    }


class CoordinatorTests(unittest.TestCase):
    def setUp(self):
        self.store = rc.MemoryStore([environment()])
        self.binding = binding()
        self.ssm = deepcopy(SSM)
        self.reads = []

    def coordinator(self, approved=None, evidence=None, commands=rc.COMMANDS, store=None):
        def publication(name):
            self.reads.append(name)
            return deepcopy(self.ssm)
        context = rc.TrustedContext(deepcopy(SCOPE), PARAMETER, frozenset(commands),
                                    deepcopy(approved if approved is not None else self.binding), deepcopy(evidence))
        return rc.Coordinator(store or self.store, context, publication, clock=lambda: "2026-12-04T01:00:00+00:00")

    def run_command(self, command, **kwargs):
        selected = kwargs.pop("binding", self.binding)
        evidence = kwargs.get("evidence")
        return self.coordinator(selected, evidence).execute(command, binding=selected, **kwargs)

    def reserve(self):
        result = self.run_command("reserve")
        self.assertEqual(result["status"], "COMMITTED")
        self.assertFalse(result["execution_allowed"])
        return result

    def claim(self):
        self.reserve()
        result = self.run_command("claim-execution")
        self.assertEqual(result["status"], "EXECUTION_GRANTED")
        self.assertTrue(result["execution_allowed"])
        return result

    def evidence(self, claim, **changes):
        result = {"kind": "execution", "reference": deepcopy(REFERENCE),
                  "operation_id": claim["operation_id"], "binding_sha256": claim["binding_sha256"],
                  "execution_claim_id": claim["execution_claim_id"], "executor": deepcopy(self.binding["executor"]),
                  "execution_status": "COMPLETED", "terraform_exit_code": 0, "acceptance": "PASSED"}
        result.update(changes)
        return result

    def record(self, claim, evidence):
        return self.run_command("record-outcome", evidence=evidence,
                                execution_claim_id=claim["execution_claim_id"])

    def test_reserve_claim_accept_and_preserve_history(self):
        claim = self.claim()
        self.assertEqual(self.reads, [PARAMETER])
        result = self.record(claim, self.evidence(claim))
        self.assertEqual((result["state"], result["outcome"]), ("COMPLETED", "SUCCEEDED"))
        self.assertIsNone(result["active_operation_id"])
        self.assertEqual(result["eligibility_epoch"], 4)
        self.assertEqual(result["environment_revision"], 13)
        self.assertIn("OPERATION#" + claim["operation_id"], self.store.records)
        repeated = self.run_command("reserve")
        self.assertEqual(repeated["status"], "ALREADY_RECORDED")
        self.assertFalse(repeated["execution_allowed"])

    def test_duplicate_claim_and_status_never_regrant(self):
        claim = self.claim()
        repeated = self.run_command("claim-execution")
        self.assertEqual(repeated["status"], "ALREADY_RECORDED")
        self.assertFalse(repeated["execution_allowed"])
        self.assertEqual(rc.exit_code(repeated), 1)
        status = self.coordinator().execute("status", identifier=claim["operation_id"])
        self.assertEqual(status["state"], "EXECUTION_CLAIMED")
        self.assertFalse(status["execution_allowed"])

    def test_status_observes_idle_or_uninitialized_environment_without_writes(self):
        for records, reason in (([environment()], "SNAPSHOT"), ([], "UNINITIALIZED")):
            store = rc.MemoryStore(records)
            before = deepcopy(store.records)
            result = self.coordinator(store=store).execute("status")
            self.assertEqual((result["status"], result["reason"]), ("OBSERVED", reason))
            self.assertFalse(result["execution_allowed"])
            self.assertEqual(store.records, before)

    def test_status_exposes_copied_planning_publication_without_authority(self):
        before = deepcopy(self.store.records)
        result = self.coordinator().execute("status")
        self.assertEqual(result["scope"], SCOPE)
        self.assertEqual(result["publication"], PUBLICATION)
        self.assertFalse(result["execution_allowed"])
        result["publication"]["version"] = 999
        result["scope"]["account_id"] = "999999999999"
        self.assertEqual(self.store.records, before)
        self.binding = binding("foundation")
        self.reserve()
        blocked = self.coordinator().execute("status")
        self.assertEqual(blocked["eligibility"], "BLOCKED")
        self.assertIsNone(blocked["publication"])
        self.assertFalse(blocked["execution_allowed"])
        missing = self.coordinator(store=rc.MemoryStore()).execute("status")
        self.assertNotIn("publication", missing)

    def test_changed_plan_same_identity_conflicts(self):
        original = self.reserve()
        changed = deepcopy(self.binding)
        changed["artifact"]["plan_sha256"] = "0" * 64
        self.assertEqual(rc.operation_id(changed), original["operation_id"])
        result = self.run_command("reserve", binding=changed)
        self.assertEqual((result["status"], result["reason"]), ("REJECTED", "BINDING_CONFLICT"))

    def test_unapproved_request_cannot_select_authority(self):
        changed = deepcopy(self.binding)
        changed["backend"]["bucket"] = "another-state"
        result = self.coordinator().execute("reserve", binding=changed)
        self.assertEqual(result["status"], "ERROR")
        denied = self.coordinator(commands={"status"}).execute("reserve", binding=self.binding)
        self.assertEqual(denied["reason"], "COMMAND_NOT_AUTHORIZED")
        self.assertIsNone(self.store.records["ENVIRONMENT"]["active_operation_id"])

    def test_stale_epoch_and_publication_cannot_reserve(self):
        for field, value in (("eligibility_epoch", 3), ("publication", dict(PUBLICATION, version=6))):
            with self.subTest(field=field):
                candidate = deepcopy(self.binding)
                candidate["foundation"][field] = value
                result = self.run_command("reserve", binding=candidate)
                self.assertEqual(result["reason"], "FOUNDATION_NOT_ELIGIBLE")
                self.assertIsNone(self.store.records["ENVIRONMENT"]["active_operation_id"])

    def test_application_and_foundation_contend_for_same_owner(self):
        owner = self.reserve()["operation_id"]
        for candidate in (binding(run_id="101"), binding("foundation")):
            result = self.run_command("reserve", binding=candidate)
            self.assertEqual(result["reason"], "ENVIRONMENT_BUSY")
            self.assertEqual(self.store.records["ENVIRONMENT"]["active_operation_id"], owner)

    def test_competing_reservations_have_one_winner(self):
        barrier = Barrier(2)
        store = self.store
        original_read = store.read
        def read(keys):
            snapshot = original_read(keys)
            barrier.wait(timeout=5)
            return snapshot
        store.read = read
        def reserve(run_id):
            b = binding(run_id=run_id)
            return self.coordinator(b).execute("reserve", binding=b)
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(reserve, ("100", "101")))
        self.assertEqual(sorted(r["status"] for r in results), ["COMMITTED", "REJECTED"])
        self.assertEqual(len(store.records), 2)

    def test_competing_claims_have_one_fresh_grant(self):
        self.reserve()
        barrier = Barrier(2)
        original_read = self.store.read
        def read(keys):
            snapshot = original_read(keys)
            barrier.wait(timeout=5)
            return snapshot
        self.store.read = read
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda _: self.run_command("claim-execution"), range(2)))
        self.assertEqual(sum(r["execution_allowed"] for r in results), 1)
        self.assertEqual(sorted(r["status"] for r in results), ["EXECUTION_GRANTED", "REJECTED"])

    def test_claim_cancel_race_never_releases_granted_execution(self):
        self.reserve()
        barrier = Barrier(2)
        original_read = self.store.read
        def read(keys):
            snapshot = original_read(keys)
            barrier.wait(timeout=5)
            return snapshot
        self.store.read = read
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(self.run_command, ("claim-execution", "cancel-before-execution")))
        if results[0]["execution_allowed"]:
            self.assertIsNotNone(self.store.records["ENVIRONMENT"]["active_operation_id"])
            self.assertEqual(results[1]["status"], "REJECTED")
        else:
            self.assertEqual(results[1]["status"], "COMMITTED")
            self.assertIsNone(self.store.records["ENVIRONMENT"]["active_operation_id"])

    def test_current_publication_must_match_all_identity_fields(self):
        self.reserve()
        for field, value in (("Version", 8), ("Name", PARAMETER + ":7"), ("ARN", PARAMETER_ARN + "-other"),
                             ("Type", "SecureString"), ("Value", VALUE + " ")):
            with self.subTest(field=field):
                self.ssm = dict(SSM, **{field: value})
                result = self.run_command("claim-execution")
                self.assertFalse(result["execution_allowed"])
                self.assertNotEqual(result["status"], "COMMITTED")
        self.assertEqual(self.store.records["OPERATION#" + rc.operation_id(self.binding)]["state"], "RESERVED")

    def test_raw_and_terraform_hashes_preserve_unicode_contract(self):
        raw = json.dumps(dict(DOCUMENT, label="e\u0301"), ensure_ascii=False)
        self.ssm["Value"] = raw
        publication = self.coordinator()._current_publication()
        self.assertEqual(publication["raw_value_sha256"], hashlib.sha256(raw.encode()).hexdigest())
        normalized = raw.replace("e\u0301", "é")
        self.assertEqual(publication["terraform_value_sha256"], hashlib.sha256(normalized.encode()).hexdigest())
        self.assertNotEqual(publication["raw_value_sha256"], publication["terraform_value_sha256"])

    def test_malformed_or_foreign_publication_cannot_claim(self):
        self.reserve()
        for raw in ('{}', '[1]', '{"schema_version":1,"schema_version":1}',
                    json.dumps(dict(DOCUMENT, account_id="999999999999")),
                    json.dumps(dict(DOCUMENT, schema_version=True))):
            self.ssm["Value"] = raw
            self.assertEqual(self.run_command("claim-execution")["status"], "ERROR")

    def test_lost_reservation_ack_can_be_observed_then_claimed_once(self):
        original = self.store.commit
        def commit(before, after):
            original(before, after)
            raise rc.StoreUncertain()
        self.store.commit = commit
        self.assertEqual(self.run_command("reserve")["status"], "UNCERTAIN")
        self.store.commit = original
        self.assertEqual(self.run_command("reserve")["status"], "ALREADY_RECORDED")
        self.assertTrue(self.run_command("claim-execution")["execution_allowed"])
        self.assertFalse(self.run_command("claim-execution")["execution_allowed"])

    def test_lost_claim_ack_never_recovers_a_grant_from_status(self):
        self.reserve()
        original = self.store.commit
        def commit(before, after):
            original(before, after)
            raise rc.StoreUncertain()
        self.store.commit = commit
        result = self.run_command("claim-execution")
        self.assertEqual(result["status"], "UNCERTAIN")
        self.assertFalse(result["execution_allowed"])
        self.store.commit = original
        self.assertFalse(self.run_command("claim-execution")["execution_allowed"])
        self.assertEqual(self.run_command("cancel-before-execution")["reason"], "EXECUTION_MAY_HAVE_STARTED")
        self.assertIsNotNone(self.store.records["ENVIRONMENT"]["active_operation_id"])

    def test_uncertain_claim_without_commit_still_grants_nothing(self):
        self.reserve()
        self.store.commit = lambda *_: (_ for _ in ()).throw(rc.StoreUncertain())
        result = self.run_command("claim-execution")
        self.assertEqual((result["status"], result["execution_allowed"]), ("UNCERTAIN", False))

    def test_failed_apply_or_acceptance_requires_recovery(self):
        for changes in ({"terraform_exit_code": 1}, {"acceptance": "FAILED"},
                        {"execution_status": "UNKNOWN", "terraform_exit_code": None}):
            with self.subTest(changes=changes):
                self.setUp()
                claim = self.claim()
                evidence = self.evidence(claim, **changes)
                result = self.record(claim, evidence)
                self.assertEqual(result["state"], "RECOVERY_REQUIRED")
                self.assertEqual(result["active_operation_id"], claim["operation_id"])
                self.assertEqual(self.record(claim, evidence)["status"], "ALREADY_RECORDED")
                self.assertFalse(self.run_command("claim-execution")["execution_allowed"])

    def test_claim_and_executor_evidence_cannot_be_substituted(self):
        claim = self.claim()
        evidence = self.evidence(claim, execution_claim_id="another-claim")
        self.assertEqual(self.record(claim, evidence)["status"], "ERROR")
        evidence = self.evidence(claim, executor=dict(self.binding["executor"], run_attempt=2))
        self.assertEqual(self.record(claim, evidence)["status"], "ERROR")
        forged = self.evidence(claim)
        result = self.coordinator(evidence=None).execute("record-outcome", binding=self.binding,
                    evidence=forged, execution_claim_id=claim["execution_claim_id"])
        self.assertEqual(result["status"], "ERROR")
        self.assertIsNotNone(self.store.records["ENVIRONMENT"]["active_operation_id"])

    def test_records_and_results_exclude_arbitrary_evidence_payloads(self):
        claim = self.claim()
        before = deepcopy(self.store.records)
        evidence = self.evidence(claim, acceptance_log="synthetic-sensitive-value")
        result = self.record(claim, evidence)
        self.assertEqual(result["status"], "ERROR")
        self.assertNotIn("synthetic-sensitive-value", json.dumps(result))
        self.assertEqual(self.store.records, before)

    def test_late_completion_cannot_release_next_operation(self):
        claim = self.claim()
        evidence = self.evidence(claim)
        self.record(claim, evidence)
        next_binding = binding(run_id="101")
        next_result = self.run_command("reserve", binding=next_binding)
        self.assertEqual(self.record(claim, evidence)["status"], "ALREADY_RECORDED")
        conflict = dict(evidence, acceptance="FAILED")
        self.assertEqual(self.record(claim, conflict)["reason"], "OUTCOME_CONFLICT")
        self.assertEqual(self.store.records["ENVIRONMENT"]["active_operation_id"], next_result["operation_id"])

    def test_lost_completion_ack_is_idempotent_without_releasing_new_owner(self):
        claim = self.claim()
        evidence = self.evidence(claim)
        original = self.store.commit
        def commit(before, after):
            original(before, after)
            raise rc.StoreUncertain()
        self.store.commit = commit
        self.assertEqual(self.record(claim, evidence)["status"], "UNCERTAIN")
        self.store.commit = original
        next_result = self.run_command("reserve", binding=binding(run_id="101"))
        self.assertEqual(self.record(claim, evidence)["status"], "ALREADY_RECORDED")
        self.assertEqual(self.store.records["ENVIRONMENT"]["active_operation_id"], next_result["operation_id"])

    def test_cancel_is_only_available_before_claim(self):
        self.reserve()
        result = self.run_command("cancel-before-execution")
        self.assertEqual(result["outcome"], "CANCELLED_BEFORE_EXECUTION")
        self.assertFalse(self.run_command("claim-execution")["execution_allowed"])
        self.assertEqual(self.run_command("cancel-before-execution")["status"], "ALREADY_RECORDED")

    def test_first_bootstrap_blocks_and_never_overwrites_eligibility(self):
        self.store = rc.MemoryStore()
        self.assertEqual(self.run_command("reserve")["reason"], "UNINITIALIZED")
        evidence = {"kind": "bootstrap", "scope": deepcopy(SCOPE), "reference": deepcopy(REFERENCE)}
        result = self.run_command("initialize-blocked", evidence=evidence)
        self.assertEqual((result["eligibility"], result["eligibility_epoch"]), ("BLOCKED", 0))
        self.assertFalse(result["execution_allowed"])
        self.store = rc.MemoryStore([environment()])
        result = self.run_command("initialize-blocked", evidence=evidence)
        self.assertEqual(result["status"], "ALREADY_RECORDED")
        self.assertEqual(result["eligibility_epoch"], 4)

    def test_foundation_reserves_blocked_and_qualifies_only_after_success(self):
        self.binding = binding("foundation")
        reserved = self.reserve()
        self.assertEqual((reserved["eligibility"], reserved["eligibility_epoch"]), ("BLOCKED", 5))
        claim = self.run_command("claim-execution")
        self.assertEqual(self.reads, [])  # A first foundation Apply may have no SSM publication yet.
        evidence = self.evidence(claim, publication=deepcopy(PUBLICATION))
        result = self.record(claim, evidence)
        self.assertEqual((result["eligibility"], result["eligibility_epoch"]), ("ELIGIBLE", 6))
        self.assertIsNone(result["active_operation_id"])
        stale = binding()
        self.assertEqual(self.run_command("reserve", binding=stale)["reason"], "FOUNDATION_NOT_ELIGIBLE")

    def test_foundation_cancel_destroy_and_failure_stay_blocked(self):
        self.binding = binding("foundation")
        self.reserve()
        self.assertEqual(self.run_command("cancel-before-execution")["eligibility"], "BLOCKED")
        self.binding = binding("foundation", run_id="101", mode="destroy")
        claim = self.claim()
        result = self.record(claim, self.evidence(claim))
        self.assertEqual((result["state"], result["eligibility"]), ("COMPLETED", "BLOCKED"))
        self.binding = binding("foundation", run_id="102")
        claim = self.claim()
        result = self.record(claim, self.evidence(claim, terraform_exit_code=1))
        self.assertEqual((result["state"], result["eligibility"]), ("RECOVERY_REQUIRED", "BLOCKED"))

    def test_foundation_cannot_approve_old_or_substituted_publication(self):
        self.binding = binding("foundation")
        claim = self.claim()
        evidence = self.evidence(claim, publication=dict(PUBLICATION, foundation_revision="0" * 40))
        self.assertEqual(self.record(claim, evidence)["status"], "ERROR")
        evidence["publication"] = dict(PUBLICATION, version=8)
        self.assertEqual(self.record(claim, evidence)["reason"], "PUBLICATION_CHANGED")
        self.assertEqual(self.store.records["ENVIRONMENT"]["eligibility"], "BLOCKED")

    def test_recovery_requires_verified_fencing_and_reconciliation(self):
        claim = self.claim()
        self.record(claim, self.evidence(claim, acceptance="FAILED"))
        evidence = {"kind": "recovery", "reference": deepcopy(REFERENCE),
                    "operation_id": claim["operation_id"], "binding_sha256": claim["binding_sha256"],
                    "executor_fenced": True, "effects_reconciled": True, "foundation_disposition": "PRESERVE"}
        for field in ("executor_fenced", "effects_reconciled"):
            self.assertEqual(self.run_command("resolve", evidence=dict(evidence, **{field: False}))["status"], "ERROR")
        denied = self.coordinator(evidence=evidence, commands={"status"}).execute("resolve", binding=self.binding, evidence=evidence)
        self.assertEqual(denied["reason"], "COMMAND_NOT_AUTHORIZED")
        result = self.run_command("resolve", evidence=evidence)
        self.assertEqual((result["outcome"], result["eligibility_epoch"]), ("RECOVERED", 4))
        self.assertIsNone(result["active_operation_id"])
        self.assertFalse(self.run_command("claim-execution")["execution_allowed"])

    def test_foundation_recovery_requires_requalification(self):
        self.binding = binding("foundation")
        claim = self.claim()
        evidence = {"kind": "recovery", "reference": deepcopy(REFERENCE),
                    "operation_id": claim["operation_id"], "binding_sha256": claim["binding_sha256"],
                    "executor_fenced": True, "effects_reconciled": True, "foundation_disposition": "PRESERVE"}
        self.assertEqual(self.run_command("resolve", evidence=evidence)["status"], "ERROR")
        evidence["foundation_disposition"] = "BLOCK"
        result = self.run_command("resolve", evidence=evidence)
        self.assertEqual((result["state"], result["eligibility"]), ("COMPLETED", "BLOCKED"))
        self.assertEqual(result["eligibility_epoch"], 6)

    def test_unknown_schema_missing_history_and_inconsistent_owner_fail_closed(self):
        self.reserve()
        initial = deepcopy(self.store.records)
        op_key = "OPERATION#" + rc.operation_id(self.binding)
        mutations = [lambda r: r["ENVIRONMENT"].update(schema_version=2),
                     lambda r: r["ENVIRONMENT"].update(revision=True),
                     lambda r: r.pop("ENVIRONMENT"),
                     lambda r: r["ENVIRONMENT"].update(active_operation_id=None),
                     lambda r: r[op_key].update(binding_sha256="0" * 64),
                     lambda r: r[op_key].update(state="COMPLETED", outcome="RECOVERED"),
                     lambda r: r[op_key].update(unrecognized="field")]
        for mutation in mutations:
            self.store.records = deepcopy(initial)
            mutation(self.store.records)
            result = self.run_command("claim-execution")
            self.assertEqual(result["status"], "ERROR")
            self.assertFalse(result["execution_allowed"])

    def test_future_timestamp_does_not_expire_ownership(self):
        self.reserve()
        self.store.records["ENVIRONMENT"]["updated_at"] = "1900-01-01T00:00:00Z"
        result = self.run_command("reserve", binding=binding(run_id="101"))
        self.assertEqual(result["reason"], "ENVIRONMENT_BUSY")

    def test_storage_failures_do_not_release_or_grant_authority(self):
        self.reserve()
        original_read = self.store.read
        before = deepcopy(self.store.records)
        self.store.read = lambda *_: (_ for _ in ()).throw(rc.StoreReadError())
        self.assertEqual(self.run_command("claim-execution")["reason"], "SNAPSHOT_UNAVAILABLE")
        self.store.read = original_read
        self.store.commit = lambda *_: (_ for _ in ()).throw(rc.StoreRejected("AccessDeniedException"))
        result = self.run_command("claim-execution")
        self.assertEqual((result["status"], result["reason"]), ("ERROR", "STORE_WRITE_REJECTED"))
        self.assertFalse(result["execution_allowed"])
        self.assertEqual(self.store.records, before)


class SdkTests(unittest.TestCase):
    def client(self, **options):
        return boto3.client("dynamodb", region_name="us-east-1", aws_access_key_id="test",
                            aws_secret_access_key="test", config=Config(**(options or rc.dynamodb_client_config())))

    def test_adapter_requires_no_sdk_retries_and_matching_region(self):
        with self.assertRaises(ValueError):
            rc.DynamoStore(self.client(retries={"total_max_attempts": 2}), SCOPE["table_arn"])
        with self.assertRaises(ValueError):
            rc.DynamoStore(self.client(), SCOPE["table_arn"].replace("us-east-1", "us-west-2"))

    def test_transactional_snapshot_and_conditional_writes_use_real_sdk_shapes(self):
        client = self.client()
        store = rc.DynamoStore(client, SCOPE["table_arn"])
        env = environment()
        new = dict(env, revision=11, active_operation_id="f" * 64)
        requests = []
        client.meta.events.register("before-parameter-build.dynamodb.TransactWriteItems",
                                    lambda params, **_: requests.append(deepcopy(params)))
        with Stubber(client) as stub:
            stub.add_response("transact_get_items", {"Responses": [{"Item": {k: store.serialize(v) for k, v in env.items()}}, {}]},
                              {"TransactItems": [{"Get": {"TableName": SCOPE["table_arn"], "Key": {"pk": {"S": key}}}}
                                                 for key in ("ENVIRONMENT", "OPERATION#missing")]})
            self.assertEqual(store.read(["ENVIRONMENT", "OPERATION#missing"]), [env, None])
            for _ in range(2):
                stub.add_response("transact_write_items", deepcopy(ACK), {"TransactItems": ANY, "ClientRequestToken": ANY})
                store.commit([env, None], [new, {"pk": "OPERATION#new", "state": "RESERVED"}])
            stub.assert_no_pending_responses()
        self.assertNotEqual(requests[0]["ClientRequestToken"], requests[1]["ClientRequestToken"])
        puts = [entry["Put"] for entry in requests[0]["TransactItems"]]
        self.assertEqual(puts[1]["ConditionExpression"], "attribute_not_exists(#pk)")
        self.assertEqual(set(puts[0]["ExpressionAttributeNames"].values()), set(env))
        self.assertIn("active_operation_id", puts[0]["ExpressionAttributeNames"].values())
        self.assertEqual(puts[0]["Item"]["revision"], {"N": "11"})

    def test_error_classification_never_treats_unknown_write_as_rejection(self):
        for code, status, error_type in (("TransactionCanceledException", 400, rc.StoreRejected),
                                        ("AccessDeniedException", 400, rc.StoreRejected),
                                        ("InternalServerError", 500, rc.StoreUncertain),
                                        ("TransactionInProgressException", 400, rc.StoreUncertain)):
            with self.subTest(code=code):
                client = self.client()
                with Stubber(client) as stub:
                    stub.add_client_error("transact_write_items", service_error_code=code, http_status_code=status,
                                          expected_params={"TransactItems": ANY, "ClientRequestToken": ANY})
                    with self.assertRaises(error_type):
                        rc.DynamoStore(client, SCOPE["table_arn"]).commit([None], [environment()])
                    stub.assert_no_pending_responses()

    def test_retried_or_malformed_success_is_uncertain(self):
        for response in ({}, {"ResponseMetadata": {"HTTPStatusCode": 200, "RetryAttempts": 1}}):
            client = self.client()
            with Stubber(client) as stub:
                stub.add_response("transact_write_items", response, {"TransactItems": ANY, "ClientRequestToken": ANY})
                with self.assertRaises(rc.StoreUncertain):
                    rc.DynamoStore(client, SCOPE["table_arn"]).commit([None], [environment()])

    def test_sdk_claim_requires_a_fresh_acknowledgement(self):
        approved = binding()
        context = rc.TrustedContext(SCOPE, PARAMETER, frozenset(rc.COMMANDS), approved)
        memory = rc.MemoryStore([environment()])
        rc.Coordinator(memory, context, lambda _: SSM).execute("reserve", binding=approved)
        identifier = rc.operation_id(approved)
        records = memory.read(["ENVIRONMENT", "OPERATION#" + identifier])
        for response, expected in ((ACK, "EXECUTION_GRANTED"), ({}, "UNCERTAIN"),
                                   ({"ResponseMetadata": {"HTTPStatusCode": 200, "RetryAttempts": 1}}, "UNCERTAIN")):
            client = self.client()
            store = rc.DynamoStore(client, SCOPE["table_arn"])
            with Stubber(client) as stub:
                stub.add_response("transact_get_items", {"Responses": [
                    {"Item": {k: store.serialize(v) for k, v in record.items()}} for record in records
                ]}, {"TransactItems": ANY})
                stub.add_response("transact_write_items", deepcopy(response),
                                  {"TransactItems": ANY, "ClientRequestToken": ANY})
                result = rc.Coordinator(store, context, lambda _: SSM).execute("claim-execution", binding=approved)
                self.assertEqual(result["status"], expected)
                self.assertEqual(result["execution_allowed"], expected == "EXECUTION_GRANTED")
                stub.assert_no_pending_responses()
        client = self.client()
        client.transact_write_items = lambda **_: (_ for _ in ()).throw(ReadTimeoutError(endpoint_url="https://synthetic"))
        with self.assertRaises(rc.StoreUncertain):
            rc.DynamoStore(client, SCOPE["table_arn"]).commit([None], [environment()])

    def test_ssm_reads_exact_current_parameter_without_decryption(self):
        client = boto3.client("ssm", region_name="us-east-1", aws_access_key_id="test", aws_secret_access_key="test")
        with Stubber(client) as stub:
            stub.add_response("get_parameter", {"Parameter": deepcopy(SSM)}, {"Name": PARAMETER, "WithDecryption": False})
            self.assertEqual(rc.SsmPublicationReader(client)(PARAMETER), SSM)
            stub.assert_no_pending_responses()


class CliTests(unittest.TestCase):
    def test_cli_is_offline_only_and_rejects_duplicate_json_keys(self):
        fixture = {"trusted": {"scope": SCOPE, "parameter_name": PARAMETER, "permitted_commands": ["status"]},
                   "records": [environment()], "request": {}}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "fixture.json"
            path.write_text(json.dumps(fixture))
            command = [sys.executable, str(ROOT / "scripts/deployment/release_coordinator.py"),
                       "status", "--offline-fixture", str(path)]
            result = subprocess.run(command, text=True, capture_output=True, check=True)
            data = json.loads(result.stdout)
            self.assertEqual(data["status"], "OBSERVED")
            self.assertTrue(data["offline_only"])
            self.assertFalse(data["execution_allowed"])
            path.write_text('{"trusted":{},"trusted":{}}')
            result = subprocess.run(command, text=True, capture_output=True)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(json.loads(result.stdout)["status"], "ERROR")
            self.assertNotIn("Traceback", result.stderr)


if __name__ == "__main__":
    unittest.main()

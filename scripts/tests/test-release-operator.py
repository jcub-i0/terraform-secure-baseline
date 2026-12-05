#!/usr/bin/env python3
"""Offline operator contracts. Attestation contents do not prove live AWS fencing."""

from copy import deepcopy
from datetime import datetime, timezone
import importlib.util
import json
from pathlib import Path
import re
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

import boto3
from botocore.config import Config
from botocore.stub import Stubber

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/deployment"))
import release_operator as runner
import release_coordinator as rc
import release_manifest as rm


def fixture(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), ROOT / f"scripts/tests/{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


foundation = fixture("test-foundation-release")
core = fixture("test-release-coordinator")
EXECUTION = dict(foundation.EXECUTION, workflow_ref="example/platform/.github/workflows/release-operator.yml@refs/heads/main", job="mutate", actor_id=44)
NOW = datetime(2026, 12, 4, 12, tzinfo=timezone.utc)
POLICY = {"environment": "dev-operator", "role_arn": "arn:aws:iam::123456789012:role/release-coordination/unit-dev-release-operator",
          "authorized_user_ids": [44, 55]}


class OperatorTests(unittest.TestCase):
    def setUp(self):
        self.policy = deepcopy(POLICY)
        self.execution = deepcopy(EXECUTION)
        self.selected = self.select()
        self.store = rc.MemoryStore([core.environment()])
        self.binding = core.binding()
        self.controller = rc.Coordinator(self.store, runner.context(self.selected, rc.COMMANDS, binding=self.binding), lambda _: core.SSM)
        self.table = {"TableArn": core.SCOPE["table_arn"], "TableId": "table-incarnation-1", "TableStatus": "ACTIVE"}
        self.ddb = Mock()
        self.ddb.describe_table.side_effect = lambda **kw: {"Table": deepcopy(self.table)}
        self.ddb.scan.return_value = {"Items": []}
        self.s3 = Mock()
        self.s3.put_object.return_value = {"VersionId": "retained-version"}
        self.github = foundation.fixtures.GitHub()
        self.github.run["path"] = ".github/workflows/release-operator.yml"
        self.github.run["actor"].update(id=44, type="User")
        self.github.jobs = [{"id": i, "run_id": 123, "head_sha": EXECUTION["commit_sha"], "name": name,
                             "status": "completed", "conclusion": "success"} for i, name in enumerate(runner.JOB_NAMES.values(), 10)]
        self.github.environment["name"] = "dev-operator"
        self.github.reviews[0]["environments"][0]["name"] = "dev-operator"
        self.evidence = None
        self.packet = None
        self.identifier = None

    def select(self, **kwargs):
        args = {"raw": rc.canonical({"schema_version": 1, "targets": {"dev": self.policy}}),
                "foundation_raw": foundation.REGISTRY, "application_raw": foundation.EMPTY,
                "coordinators": foundation.fixtures.fixtures.COORDINATORS, "target_id": "dev", "execution": self.execution}
        args.update(kwargs)
        return runner.select_target(**args)

    def prepare(self, command="resolve", disposition="PRESERVE", kind="application"):
        self.command = command
        self.identifier = None
        if command == "initialize-blocked":
            self.store = rc.MemoryStore()
            assessment = {"first_use": True, "history_intact": True, "table_empty": True,
                          "provenance": "Administrator verified creation history and consistent empty scan; retained reference below."}
        elif command == "status":
            assessment = None
        else:
            self.binding = core.binding(kind)
            self.controller = rc.Coordinator(self.store, runner.context(self.selected, rc.COMMANDS, binding=self.binding), lambda _: core.SSM)
            result = self.controller.execute("reserve", binding=self.binding)
            self.assertEqual(result["status"], "COMMITTED")
            self.identifier = result["operation_id"]
            if command == "resolve":
                self.assertEqual(self.controller.execute("claim-execution", binding=self.binding)["status"], "EXECUTION_GRANTED")
                assessment = {"executor_fenced": True, "effects_reconciled": True, "fence_maintained": True,
                              "fencing": "Existing sessions denied and new assumptions prevented outside executor authority.",
                              "reconciliation": "Infrastructure/state reconciled; accepted AWS operations settled.",
                              "foundation_disposition": disposition}
            else:
                assessment = {"reason": "Superseded before execution."}
        observed = runner.snapshot(self.selected, self.store, self.identifier)
        self.evidence = None if command == "status" else {
            "schema_version": 1, "scope": deepcopy(core.SCOPE), "table_id": self.table["TableId"], "command": command,
            "operation_id": self.identifier, "snapshot_sha256": rc.digest(observed), "attestor_user_id": 44,
            "valid_until": "2026-12-04T13:00:00Z", "assessment": assessment,
            "references": [{"uri": "protected://synthetic/recovery-evidence", "sha256": "b" * 64}]}
        self.evidence_id = "decision-1" if self.evidence else None
        self.packet = runner.make_candidate(self.selected, self.execution, command, self.identifier, self.evidence_id,
                                           runner.table_identity(self.selected, self.ddb, first_use=command == "initialize-blocked"), observed, self.evidence, NOW)
        return self.packet

    def mutate(self, **kwargs):
        args = {"selected": self.selected, "execution": self.execution, "command": self.command,
                "identifier": self.identifier, "evidence_id": self.evidence_id, "packet": self.packet,
                "evidence": self.evidence, "store": self.store, "dynamodb": self.ddb, "s3": self.s3,
                "read_publication": lambda _: core.SSM, "token": "synthetic-token", "fetch": self.github, "clock": lambda: NOW}
        args.update(kwargs)
        return runner.mutate(**args)

    def assert_denied(self, **kwargs):
        before = deepcopy(self.store.records)
        with self.assertRaises((ValueError, KeyError, TypeError, rm.ManifestError)):
            self.mutate(**kwargs)
        self.assertEqual(self.store.records, before)

    def test_default_requires_independent_approval(self):
        self.assertTrue(self.selected["operator"]["require_independent_operator_approval"])
        self.prepare()
        result = self.mutate()
        self.assertEqual(result["result"]["outcome"], "RECOVERED")
        self.assertFalse(result["execution_allowed"])
        self.assertFalse(result["result"]["execution_allowed"])
        retained = rc.read_json(self.s3.put_object.call_args_list[0].kwargs["Body"])
        self.assertEqual(retained["approval"]["reviewer"]["id"], 55)
        self.assertTrue(retained["approval"]["require_independent_operator_approval"])
        self.assertEqual(self.store.records["ENVIRONMENT"]["eligibility"], "ELIGIBLE")

    def test_single_operator_still_requires_an_authorized_recorded_approval(self):
        self.policy["require_independent_operator_approval"] = False
        self.selected = self.select()
        self.github.environment["protection_rules"][0]["prevent_self_review"] = False
        self.github.reviews[0]["user"].update(id=44, login=EXECUTION["actor"])
        self.prepare()
        result = self.mutate()
        self.assertEqual(result["result"]["status"], "COMMITTED")
        retained = rc.read_json(self.s3.put_object.call_args_list[0].kwargs["Body"])
        self.assertFalse(retained["approval"]["require_independent_operator_approval"])
        self.assertEqual(retained["approval"]["reviewer"]["id"], 44)

    def test_independent_mode_rejects_self_approval(self):
        self.prepare()
        self.github.reviews[0]["user"].update(id=44, login=EXECUTION["actor"])
        self.assert_denied()

    def test_single_operator_rejects_missing_approval(self):
        self.policy["require_independent_operator_approval"] = False
        self.selected = self.select()
        self.github.environment["protection_rules"][0]["prevent_self_review"] = False
        self.prepare()
        self.github.reviews = []
        self.assert_denied()

    def test_environment_policy_and_reviewer_substitution_are_rejected(self):
        self.prepare()
        original = deepcopy(self.github.environment)
        for field, value in (("can_admins_bypass", True), ("protection_rules", []), ("deployment_branch_policy", None)):
            with self.subTest(field=field):
                self.github.environment = dict(original, **{field: value})
                self.assert_denied()
        self.github.environment = original
        self.github.environment["protection_rules"][0]["prevent_self_review"] = False
        self.assert_denied()
        self.github.environment["protection_rules"][0]["prevent_self_review"] = True
        self.github.reviews[0]["user"]["id"] = 999
        self.assert_denied()

    def test_fresh_dispatch_and_exact_workflow_required(self):
        for field, value in (("run_attempt", 2), ("workflow_ref", EXECUTION["workflow_ref"].replace("main", "feature")),
                             ("workflow_sha", "f" * 40)):
            with self.subTest(field=field), self.assertRaises(rm.ManifestError):
                self.select(execution=dict(self.execution, **{field: value}))

    def test_dispatch_cannot_override_approval_policy_or_scope(self):
        for changes in ({"require_independent_operator_approval": "false"}, {"require_independent_operator_approval": None},
                        {"environment": "unit-dev-release-coordinator"}, {"environment": "dev-plan"},
                        {"role_arn": foundation.TARGET["execution"]["apply_role_arn"]},
                        {"role_arn": POLICY["role_arn"].replace("123456789012", "999999999999")}, {"extra": True}):
            with self.subTest(changes=changes), self.assertRaises(rm.ManifestError):
                self.select(raw=rc.canonical({"schema_version": 1, "targets": {"dev": dict(POLICY, **changes)}}))

    def test_status_is_read_only_and_cannot_enter_mutation(self):
        self.prepare("status")
        before = deepcopy(self.store.records)
        self.assertFalse(self.packet["execution_allowed"])
        self.assert_denied()
        self.assertEqual(self.store.records, before)
        self.s3.put_object.assert_not_called()
        policy = runner.read_policy(self.selected)
        self.assertEqual(policy["Statement"][0]["Action"], ["dynamodb:GetItem", "dynamodb:DescribeTable", "dynamodb:Scan"])
        self.assertNotIn("Put", rc.canonical(policy).decode())

    def test_initialize_creates_blocked_without_execution_authority(self):
        self.prepare("initialize-blocked")
        result = self.mutate()
        self.assertEqual((result["result"]["eligibility"], result["result"]["eligibility_epoch"]), ("BLOCKED", 0))
        self.assertIsNone(self.store.records["ENVIRONMENT"]["active_operation_id"])
        self.assertEqual(len(self.store.records), 1)

    def test_initialize_rejects_restore_or_missing_history_provenance(self):
        self.prepare("initialize-blocked")
        self.table["RestoreSummary"] = {"SourceTableArn": core.SCOPE["table_arn"]}
        self.assert_denied()
        del self.table["RestoreSummary"]
        for name in ("first_use", "history_intact", "table_empty"):
            with self.subTest(name=name):
                evidence = deepcopy(self.evidence)
                evidence["assessment"][name] = False
                self.assert_denied(evidence=evidence)

    def test_initialize_rejects_orphan_history_or_incomplete_scan(self):
        self.prepare("initialize-blocked")
        for page in ({"Items": [{"pk": {"S": "OPERATION#old"}}]},
                     {"Items": [], "LastEvaluatedKey": {"pk": {"S": "older"}}}):
            with self.subTest(page=page):
                self.ddb.scan.return_value = page
                self.assert_denied()
        self.assertEqual(self.ddb.scan.call_args.kwargs,
                         {"TableName": core.SCOPE["table_arn"], "ConsistentRead": True, "Limit": 1, "ProjectionExpression": "pk"})

    def test_initialize_never_resets_existing_environment(self):
        self.prepare("initialize-blocked")
        self.store.records["ENVIRONMENT"] = core.environment()
        result = self.mutate()
        self.assertEqual(result["result"]["reason"], "REVIEWED_SNAPSHOT_CHANGED")
        self.assertEqual(self.store.records["ENVIRONMENT"], core.environment())

    def test_cancellation_closes_only_unclaimed_reservation(self):
        self.prepare("cancel-before-execution")
        result = self.mutate()
        self.assertEqual(result["result"]["outcome"], "CANCELLED_BEFORE_EXECUTION")
        self.assertIsNone(self.store.records["ENVIRONMENT"]["active_operation_id"])
        self.assertIn("OPERATION#" + self.identifier, self.store.records)

    def test_claim_during_review_invalidates_cancellation(self):
        self.prepare("cancel-before-execution")
        self.controller.execute("claim-execution", binding=self.binding)
        result = self.mutate()
        self.assertEqual(result["result"]["reason"], "REVIEWED_SNAPSHOT_CHANGED")
        self.assertEqual(self.store.records["ENVIRONMENT"]["active_operation_id"], self.identifier)

    def test_cancel_claim_transaction_race_preserves_winner(self):
        self.prepare("cancel-before-execution")
        original = self.store.commit
        def raced(before, after):
            self.store.commit = original
            self.controller.execute("claim-execution", binding=self.binding)
            return original(before, after)
        self.store.commit = raced
        result = self.mutate()
        self.assertEqual(result["result"]["reason"], "CONDITIONAL_WRITE_REJECTED")
        self.assertEqual(self.store.records["OPERATION#" + self.identifier]["state"], "EXECUTION_CLAIMED")

    def test_recovery_requires_fence_reconciliation_and_ongoing_fence(self):
        self.prepare()
        for field in ("executor_fenced", "effects_reconciled", "fence_maintained"):
            with self.subTest(field=field):
                evidence = deepcopy(self.evidence)
                evidence["assessment"][field] = False
                self.assert_denied(evidence=evidence)

    def test_foundation_recovery_stays_blocked(self):
        self.prepare(disposition="BLOCK", kind="foundation")
        result = self.mutate()
        self.assertEqual(result["result"]["eligibility"], "BLOCKED")
        self.assertIsNone(self.store.records["ENVIRONMENT"]["publication"])

    def test_foundation_preserve_is_rejected(self):
        with self.assertRaises(rm.ManifestError):
            self.prepare(kind="foundation")

    def test_application_preserve_rereads_current_publication(self):
        self.prepare()
        result = self.mutate(read_publication=lambda _: dict(core.SSM, Version=8))
        self.assertEqual(result["result"]["status"], "REJECTED")
        self.assertEqual(self.store.records["ENVIRONMENT"]["active_operation_id"], self.identifier)

    def test_application_can_explicitly_block_foundation(self):
        self.prepare(disposition="BLOCK")
        result = self.mutate()
        self.assertEqual(result["result"]["eligibility"], "BLOCKED")

    def test_record_change_during_review_requires_new_decision(self):
        self.prepare()
        self.store.records["ENVIRONMENT"]["revision"] += 1
        result = self.mutate()
        self.assertEqual(result["result"]["reason"], "REVIEWED_SNAPSHOT_CHANGED")
        self.assertEqual(self.store.records["ENVIRONMENT"]["active_operation_id"], self.identifier)

    def test_table_replacement_and_attestor_substitution_are_rejected(self):
        self.prepare()
        self.table["TableId"] = "replacement"
        self.assert_denied()
        self.table["TableId"] = "table-incarnation-1"
        self.github.run["actor"]["id"] = 77
        self.assert_denied()

    def test_evidence_expiry_and_wrong_scope_are_rejected(self):
        self.prepare()
        for field, value in (("valid_until", "2026-12-04T11:00:00Z"), ("operation_id", "0" * 64),
                             ("attestor_user_id", 999), ("references", []), ("snapshot_sha256", "0" * 64)):
            with self.subTest(field=field):
                self.assert_denied(evidence=dict(self.evidence, **{field: value}))

    def test_changed_candidate_cannot_reuse_approval(self):
        self.prepare()
        self.packet["selection_sha256"] = "f" * 64
        self.assert_denied()

    def test_evidence_must_be_retained_before_record_mutation(self):
        self.prepare()
        self.s3.put_object.side_effect = OSError("synthetic upload loss")
        before = deepcopy(self.store.records)
        with self.assertRaises(OSError):
            self.mutate()
        self.assertEqual(self.store.records, before)
        self.assertEqual(self.s3.put_object.call_count, 1)

    def test_uncertain_transaction_is_not_retried_or_reported_as_released(self):
        self.prepare()
        commit = self.store.commit
        def lost_ack(before, after):
            commit(before, after)
            raise rc.StoreUncertain()
        self.store.commit = Mock(side_effect=lost_ack)
        result = self.mutate()
        self.assertEqual(result["result"]["status"], "UNCERTAIN")
        self.assertFalse(result["execution_allowed"])
        self.assertEqual(self.store.commit.call_count, 1)

    def test_receipt_failure_does_not_resubmit_or_hide_committed_result(self):
        self.prepare()
        self.s3.put_object.side_effect = [{"VersionId": "decision-version"}, OSError("receipt unavailable")]
        result = self.mutate()
        self.assertEqual(result["result"]["status"], "COMMITTED")
        self.assertFalse(result["receipt_retained"])
        self.assertEqual(self.s3.put_object.call_count, 2)

    def test_evidence_file_is_protected_selector_not_arbitrary_path(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            base = root / ".github/release-operator/evidence"
            base.mkdir(parents=True)
            (base / "reviewed.json").write_text('{"synthetic":true}')
            self.assertEqual(runner.load_evidence(root, "reviewed"), {"synthetic": True})
            with self.assertRaises(rm.ManifestError):
                runner.load_evidence(root, "../../outside")
            (base / "link.json").symlink_to(base / "reviewed.json")
            with self.assertRaises(rm.ManifestError):
                runner.load_evidence(root, "link")

    def test_disabled_workflow_never_runs_terraform_or_accepts_policy_override(self):
        workflow = (ROOT / ".github/workflows/release-operator.yml").read_text()
        for stage in ("inspect", "mutate"):
            match = re.search(rf"\n  {stage}:\n(.*?)(?=\n  [a-z]+:|\Z)", workflow, re.S)
            self.assertIsNotNone(match)
            self.assertRegex(match[1], r"if: \$\{\{ false(?: \&\& inputs.command != 'status')? \}\}")
            self.assertIn("id-token: write", match[1])
        inputs = workflow.split("permissions:", 1)[0]
        self.assertNotIn("require_independent", inputs)
        self.assertNotIn("terraform apply", workflow)
        self.assertNotIn("terraform destroy", workflow)
        self.assertNotIn("cancel-in-progress: true", workflow)
        self.assertIn("inline-session-policy: ${{ steps.select.outputs.read_policy }}", workflow)
        self.assertEqual(json.loads((ROOT / ".github/release-operator/targets.json").read_text()), {"schema_version": 1, "targets": {}})

    def test_sdk_first_use_read_checks_table_incarnation_and_existing_items(self):
        client = boto3.client("dynamodb", region_name="us-east-1", aws_access_key_id="test", aws_secret_access_key="test",
                              config=Config(retries={"total_max_attempts": 1}))
        with Stubber(client) as stub:
            stub.add_response("describe_table", {"Table": self.table}, {"TableName": core.SCOPE["table_arn"]})
            stub.add_response("scan", {"Items": []}, {"TableName": core.SCOPE["table_arn"], "ConsistentRead": True,
                                                       "Limit": 1, "ProjectionExpression": "pk"})
            observed = runner.table_identity(self.selected, client, first_use=True)
        self.assertEqual(observed["table_id"], "table-incarnation-1")
        self.assertTrue(observed["empty_confirmed"])

    def test_sdk_retention_uses_exact_key_version_and_encryption(self):
        client = boto3.client("s3", region_name="us-east-1", aws_access_key_id="test", aws_secret_access_key="test",
                              config=Config(retries={"total_max_attempts": 1}))
        expected = {"Bucket": foundation.TARGET["artifacts"]["bucket"], "Key": "operator-evidence/dev/123/1/decision.json",
                    "Body": b'{"synthetic":true}', "ContentType": "application/json", "ServerSideEncryption": "aws:kms",
                    "SSEKMSKeyId": foundation.TARGET["artifacts"]["kms_key_id"], "BucketKeyEnabled": True}
        with Stubber(client) as stub:
            stub.add_response("put_object", {"VersionId": "v/1"}, expected)
            reference = runner.retain(self.selected, self.execution, "decision", {"synthetic": True}, client)
        self.assertTrue(reference["uri"].endswith("?versionId=v%2F1"))
        self.assertEqual(reference["sha256"], rm.sha256(expected["Body"]))


if __name__ == "__main__":
    unittest.main()

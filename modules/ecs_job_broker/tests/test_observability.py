"""Observations preserve execution decisions; no AWS metrics or delivery proof."""

from contextlib import redirect_stdout
from copy import deepcopy
from io import StringIO
import json
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import broker
import observability
import test_broker
from test_dispatch import acknowledged


class ObservabilityTests(unittest.TestCase):
    def setUp(self):
        self.flow = test_broker.BrokerTests()
        self.flow.setUp()

    def invoke(self, **changes):
        output = StringIO()
        with redirect_stdout(output):
            try:
                result = self.flow.handle(**changes)
            except broker.RetryDelivery as error:
                result = error.result
        lines = output.getvalue().splitlines()
        self.assertEqual(len(lines), 1)
        event = json.loads(lines[0])
        self.assertEqual((event["schema_version"], event["event_type"]), (1, "JOB_BROKER_RESULT"))
        return result, event

    def terminal(self):
        self.invoke()
        self.flow.completion()

    def test_acknowledged_rejection_and_redelivery_still_report_launch_failure(self):
        self.flow.ecs.run_task.return_value = acknowledged() | {"tasks": [], "failures": [{"reason": "RESOURCE:MEMORY"}]}
        result, event = self.invoke()
        self.assertEqual(result["disposition"], "ACK")
        self.assertTrue(event["LaunchRejected"])
        self.assertFalse(event["RecoveryAttention"])
        self.flow.ledger.transact_write_items.side_effect = self.flow.collide
        _, repeated = self.invoke()
        self.assertTrue(repeated["LaunchRejected"])
        self.assertEqual(repeated["recording_outcome"], "OBSERVED")
        self.flow.ecs.run_task.assert_called_once()

    def test_unknown_launch_and_duplicate_signal_without_relaunch(self):
        self.flow.ecs.run_task.side_effect = TimeoutError("private response")
        _, event = self.invoke()
        self.assertTrue(event["RecoveryAttention"])
        self.assertFalse(event["LaunchRejected"])
        self.flow.ledger.transact_write_items.side_effect = self.flow.collide
        _, duplicate = self.invoke()
        self.assertTrue(duplicate["RecoveryAttention"])
        self.flow.ecs.run_task.assert_called_once()

    def test_accepted_launch_with_lost_recording_is_not_reported_as_rejected(self):
        def submit(**transaction):
            if len(transaction["TransactItems"]) == 4 and "Update" in transaction["TransactItems"][0]:
                raise TimeoutError("private write details")
            return self.flow.commit(**transaction)
        self.flow.ledger.transact_write_items.side_effect = submit
        _, event = self.invoke()
        self.assertEqual((event["launch_outcome"], event["recording_outcome"]), ("ACCEPTED", "UNKNOWN"))
        self.assertTrue(event["RecoveryAttention"] and event["BrokerFault"])
        self.assertFalse(event["LaunchRejected"])

    def test_budget_loss_after_admission_keeps_correlation_and_obligation(self):
        def budget(ms):
            if ms == 35000:
                raise broker.BudgetExceeded()
        _, event = self.invoke(check_budget=budget)
        self.assertEqual(event["request_pk"], self.flow.item["pk"]["S"])
        self.assertTrue(event["BrokerFault"] and event["RecoveryAttention"])
        self.assertNotIn("launch_outcome", event)
        self.flow.ecs.run_task.assert_not_called()

    def test_expected_gate_slot_and_request_denials_are_not_broker_faults(self):
        for reason in ("REQUEST_REJECTED", "PRODUCER_NOT_AUTHORIZED", "ADMISSION_REJECTED:GATE_NOT_ELIGIBLE", "ADMISSION_REJECTED:SLOT_UNAVAILABLE", "ADMISSION_CONFLICT:INTENT_CONFLICT"):
            with self.subTest(reason=reason):
                result = broker.DeliveryResult(broker.Disposition.RETRY, reason)
                event = observability.diagnostic_event(result, self.flow.context)
                self.assertFalse(any(event[name] for name in observability.SIGNALS))

    def test_accounting_permission_and_catalog_faults_are_actionable(self):
        for reason in ("INVALID_CATALOG", "ADMISSION_REJECTED:ACCOUNTING_CONDITION_FAILED", "ADMISSION_REJECTED:PERMISSION_DENIED", "DUPLICATE_INVALID_RECORD"):
            with self.subTest(reason=reason):
                event = observability.diagnostic_event(broker.DeliveryResult(broker.Disposition.RETRY, reason), self.flow.context)
                self.assertTrue(event["BrokerFault"])

    def test_nonzero_exit_is_attributed_to_its_own_container(self):
        self.terminal()
        self.flow.body["detail"]["containers"] = [{"name": "archive", "exitCode": 0}, {"name": "helper", "exitCode": 23}]
        self.flow.catalog = None
        result, event = self.invoke()
        self.assertEqual(result["disposition"], "ACK")
        self.assertTrue(event["TaskFailure"])
        self.assertEqual(event["task_diagnostics"]["containers"], [{"name": "archive", "exit_code": 0}, {"name": "helper", "exit_code": 23}])
        self.assertEqual(self.flow.item["status"], {"S": "TASK_STOPPED"})

    def test_startup_failure_does_not_require_container_exit_codes(self):
        self.terminal()
        self.flow.body["detail"].update(stopCode="TaskFailedToStart", containers=[])
        result, event = self.invoke()
        self.assertEqual(result["disposition"], "ACK")
        self.assertTrue(event["TaskFailure"])
        self.assertEqual(event["task_diagnostics"]["exit_information"], "UNKNOWN")

    def test_missing_and_malformed_optional_exits_remain_unknown(self):
        for rows in (None, [], [None], [{"name": "archive"}], [{"name": "archive", "exit_code": True}]):
            with self.subTest(rows=rows):
                diagnostics = observability.terminal_diagnostics({"containers": rows})
                self.assertEqual(diagnostics["exit_information"], "UNKNOWN")
                self.assertFalse(diagnostics["nonzero_exit"])
                self.assertNotIn("success", diagnostics)

    def test_zero_exits_do_not_create_application_success_signal(self):
        self.terminal()
        self.flow.body["detail"]["containers"][0]["exitCode"] = 0
        _, event = self.invoke()
        self.assertFalse(event["TaskFailure"])
        self.assertEqual(event["task_diagnostics"]["exit_information"], "OBSERVED")
        self.assertNotIn("success", json.dumps(event).lower())

    def test_duplicate_completion_uses_retained_observation(self):
        self.terminal()
        _, original = self.invoke()
        calls = self.flow.ledger.transact_write_items.call_count
        self.flow.body["detail"]["containers"] = [{"name": "substituted", "exitCode": 0}]
        _, repeated = self.invoke()
        self.assertEqual(repeated["task_diagnostics"], original["task_diagnostics"])
        self.assertEqual(repeated["recording_outcome"], "OBSERVED")
        self.assertTrue(repeated["TaskFailure"])
        self.assertEqual(self.flow.ledger.transact_write_items.call_count, calls)

    def test_request_duplicate_of_stopped_task_keeps_retained_failure(self):
        request = deepcopy(self.flow.body)
        self.terminal()
        _, original = self.invoke()
        self.flow.body, self.flow.kind = request, broker.DeliveryKind.REQUEST
        self.flow.ledger.transact_write_items.side_effect = self.flow.collide
        _, repeated = self.invoke()
        self.assertEqual(repeated["task_diagnostics"], original["task_diagnostics"])
        self.assertTrue(repeated["TaskFailure"])

    def test_mismatched_task_revision_cannot_emit_task_failure_metadata(self):
        self.terminal()
        self.flow.body["detail"]["taskDefinitionArn"] += "9"
        _, event = self.invoke()
        self.assertFalse(event["TaskFailure"])
        self.assertTrue(event["BrokerFault"])
        self.assertNotIn("task_diagnostics", event)
        self.assertNotIn("task_arn", event)

    def test_early_completion_is_deferred_without_claiming_task_failure(self):
        self.flow.completion()
        _, event = self.invoke()
        self.assertFalse(any(event[name] for name in observability.SIGNALS))
        self.assertNotIn("task_diagnostics", event)

    def test_malformed_completion_json_retries_and_reports_broker_fault(self):
        self.flow.kind = broker.DeliveryKind.COMPLETION
        delivery = self.flow.event()
        delivery["Records"][0]["body"] = "{PRIVATE_INVALID_JSON"
        output = StringIO()
        with redirect_stdout(output), self.assertRaises(broker.RetryDelivery) as raised:
            broker.handle_sqs_event(
                delivery, self.flow.context,
                authenticate_delivery=self.flow.authenticate, **self.flow.runtime,
            )
        self.assertEqual(raised.exception.result.reason, "COMPLETION_INVALID_JSON")
        lines = output.getvalue().splitlines()
        self.assertEqual(len(lines), 1)
        event = json.loads(lines[0])
        self.assertEqual((event["disposition"], event["delivery_kind"]), ("RETRY", "COMPLETION"))
        self.assertTrue(event["BrokerFault"])
        self.assertFalse(any(event[name] for name in ("LaunchRejected", "RecoveryAttention", "TaskFailure")))
        self.assertNotIn("PRIVATE", lines[0])
        self.assertEqual(self.flow.ledger.mock_calls, [])
        self.flow.ecs.run_task.assert_not_called()

    def test_completion_write_uncertainty_keeps_observation_separate(self):
        self.terminal()
        self.flow.ledger.transact_write_items.side_effect = TimeoutError("private storage failure")
        _, event = self.invoke()
        self.assertTrue(event["TaskFailure"] and event["RecoveryAttention"])
        self.assertEqual(event["recording_outcome"], "UNKNOWN")
        self.assertEqual(self.flow.item["status"], {"S": "LAUNCH_ACCEPTED"})

    def test_catalog_rejection_does_not_expose_snapshots_or_approval_references(self):
        self.flow.catalog["catalog_json"] = {"S": "PRIVATE_CATALOG"}
        result, event = self.invoke()
        self.assertEqual(result.reason, "INVALID_CATALOG")
        self.assertTrue(event["BrokerFault"])
        for text in ("PRIVATE_CATALOG", "s3://evidence/", "approval_binding", "proof_sha256"):
            self.assertNotIn(text, repr(result) + json.dumps(event))
        self.flow.ledger.transact_write_items.assert_not_called()

    def test_payloads_and_free_form_terminal_reasons_are_not_logged(self):
        self.flow.body["request_key"] = "PRIVATE_REQUEST"
        self.terminal()
        self.flow.body["detail"].update(stoppedReason="PRIVATE_STOP", overrides={"command": "PRIVATE_COMMAND"})
        self.flow.body["detail"]["containers"][0]["reason"] = "PRIVATE_CONTAINER"
        _, event = self.invoke()
        self.assertNotIn("PRIVATE", json.dumps(event))

    def test_unknown_reason_and_sdk_error_text_are_not_echoed(self):
        result = broker.DeliveryResult(broker.Disposition.RETRY, "PRIVATE_REASON", error_code="PRIVATE_ERROR")
        event = observability.diagnostic_event(result, self.flow.context)
        self.assertNotIn("PRIVATE", json.dumps(event))
        self.assertEqual(event["reason"], "UNCLASSIFIED_REASON")
        self.assertTrue(event["BrokerFault"])

    def test_log_sink_failure_cannot_change_acknowledgement_or_retry(self):
        with patch("observability.print", side_effect=OSError("logging unavailable")):
            self.assertEqual(self.flow.handle()["disposition"], "ACK")
        self.flow.ledger.transact_write_items.side_effect = self.flow.collide
        self.flow.item["status"] = {"S": "LAUNCH_UNKNOWN"}
        self.flow.item.pop("task_arn")
        with patch("observability.print", side_effect=OSError("logging unavailable")):
            with self.assertRaises(broker.RetryDelivery):
                self.flow.handle()
        self.flow.ecs.run_task.assert_called_once()

    def test_untrusted_delivery_and_invalid_batch_are_safe_fault_events(self):
        self.flow.authenticate.side_effect = ValueError("PRIVATE_AUTH")
        _, event = self.invoke()
        self.assertEqual(event["delivery_kind"], "UNKNOWN")
        self.assertTrue(event["BrokerFault"])
        self.assertNotIn("PRIVATE", json.dumps(event))
        self.flow.ledger.transact_write_items.assert_not_called()
        output = StringIO()
        with redirect_stdout(output), self.assertRaises(broker.RetryDelivery):
            broker.handle_sqs_event({"Records": []}, self.flow.context, authenticate_delivery=self.flow.authenticate, **self.flow.runtime)
        self.assertEqual(json.loads(output.getvalue())["reason"], "INVALID_BATCH")

    def test_bootstrap_failure_is_emitted_once_without_event_or_exception_text(self):
        output = StringIO()
        context = SimpleNamespace(aws_request_id="invocation-1", get_remaining_time_in_millis=lambda: 60000)
        with redirect_stdout(output), patch("broker._bootstrap_config", side_effect=ValueError("PRIVATE_CONFIG")):
            with self.assertRaises(broker.RetryDelivery):
                broker.lambda_handler(self.flow.event(), context)
        lines = output.getvalue().splitlines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(json.loads(lines[0])["reason"], "BOOTSTRAP_FAILED")
        self.assertNotIn("PRIVATE", lines[0])


if __name__ == "__main__":
    unittest.main()

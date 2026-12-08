"""Capture failure must not change dispatch authority or replay ECS."""
from copy import deepcopy
from datetime import datetime, timezone
import hashlib
import json
import unittest
from unittest.mock import Mock

import evidence
from dispatch import LaunchOutcome, WriteOutcome
import test_dispatch


class EvidenceTests(unittest.TestCase):
    def setUp(self):
        self.fixture = test_dispatch.DispatchTests()
        self.fixture.setUp()
        self.capture = Mock()
        self.storage = {'bucket': 'protected-evidence', 'kms_key_id': 'arn:aws:kms:us-east-1:123456789012:key/evidence',
                        'prefix': 'job-recovery-evidence/reports/captures/'}

    def test_original_response_and_exact_attempt_are_captured(self):
        result = self.fixture.dispatch(evidence_capture=self.capture)
        binding, kind, payload = self.capture.call_args.args
        self.assertEqual(kind, 'RUN_TASK_RESPONSE')
        self.assertEqual(payload['response'], self.fixture.success)
        self.assertEqual(binding['dispatch_id'], result.dispatch_id)
        self.assertEqual(binding['attempt_id'], self.fixture.prepared.attempt_id)
        self.assertEqual(binding['launch_sha256'], hashlib.sha256(evidence.canonical(self.fixture.run_task)).hexdigest())
        self.assertFalse(result.evidence_capture_failed)

    def test_failed_capture_never_replays_or_reclassifies_launch(self):
        self.capture.side_effect = TimeoutError('private storage failure')
        result = self.fixture.dispatch(evidence_capture=self.capture)
        self.assertEqual(result.launch.outcome, LaunchOutcome.ACCEPTED)
        self.assertEqual(result.recording.outcome, WriteOutcome.CONFIRMED)
        self.assertTrue(result.evidence_capture_failed)
        self.fixture.ecs.run_task.assert_called_once()

    def test_failed_result_recording_retains_original_response(self):
        self.fixture.ledger.transact_write_items.side_effect = [test_dispatch.acknowledged(), TimeoutError()]
        result = self.fixture.dispatch(evidence_capture=self.capture)
        self.assertEqual(result.recording.outcome, WriteOutcome.UNKNOWN)
        self.capture.assert_called_once()
        self.fixture.ecs.run_task.assert_called_once()

    def test_explicit_rejection_retains_original_service_metadata(self):
        error = test_dispatch.ServiceError('AccessDeniedException', status=403)
        self.fixture.ecs.run_task.side_effect = error
        result = self.fixture.dispatch(evidence_capture=self.capture)
        self.assertEqual(result.launch.outcome, LaunchOutcome.REJECTED)
        self.assertEqual(self.capture.call_args.args[1:], ('RUN_TASK_REJECTION', {'response': error.response}))

    def test_timeout_produces_no_fabricated_rejection(self):
        self.fixture.ecs.run_task.side_effect = TimeoutError()
        result = self.fixture.dispatch(evidence_capture=self.capture)
        self.assertEqual(result.launch.outcome, LaunchOutcome.UNKNOWN)
        self.capture.assert_not_called()

    def test_unconfirmed_claim_is_positive_non_dispatch(self):
        self.fixture.ledger.transact_write_items.side_effect = TimeoutError()
        result = self.fixture.dispatch(evidence_capture=self.capture)
        self.fixture.ecs.run_task.assert_not_called()
        self.assertEqual(result.launch.outcome, LaunchOutcome.NOT_ATTEMPTED)
        self.assertEqual(self.capture.call_args.args[1:], ('NOT_DISPATCHED', {'launch_outcome': 'NOT_ATTEMPTED', 'reason': 'CLAIM_NOT_CONFIRMED'}))

    def test_budget_failure_before_launch_retains_positive_non_dispatch(self):
        def budget(required):
            if required == 23000:
                raise TimeoutError()
        with self.assertRaises(TimeoutError):
            self.fixture.dispatch(evidence_capture=self.capture, check_budget=budget)
        self.fixture.ecs.run_task.assert_not_called()
        self.assertEqual(self.capture.call_args.args[2]['reason'], 'INVOCATION_ENDED_BEFORE_LAUNCH')

    def test_capture_is_encrypted_version_bound_and_write_only(self):
        s3 = Mock(spec=['put_object'])
        s3.put_object.return_value = {'VersionId': 'v1'}
        binding = {'attempt_id': 'a', 'dispatch_id': 'd'}
        ref = evidence.capture(s3, self.storage, {'environment': 'dev'}, binding, 'RUN_TASK_RESPONSE',
                               {'response': {'createdAt': datetime(2026, 12, 7, tzinfo=timezone.utc)}})
        sent = s3.put_object.call_args.kwargs
        self.assertEqual(sent['ServerSideEncryption'], 'aws:kms')
        self.assertEqual(sent['SSEKMSKeyId'], self.storage['kms_key_id'])
        self.assertEqual(ref['sha256'], hashlib.sha256(sent['Body']).hexdigest())
        self.assertEqual(ref['version_id'], 'v1')
        self.assertTrue(ref['key'].startswith(self.storage['prefix']))

    def test_unversioned_capture_is_not_accepted(self):
        s3 = Mock()
        s3.put_object.return_value = {'VersionId': 'null'}
        with self.assertRaises(ValueError):
            evidence.capture(s3, self.storage, {}, {'attempt_id': 'a', 'dispatch_id': 'd'}, 'NOT_DISPATCHED', {})

    def test_destination_cannot_cross_application_account_or_region(self):
        evidence.validate_config(self.storage, 'reports', '123456789012', 'us-east-1')
        for field, value in [('prefix', 'job-recovery-evidence/other/captures/'), ('bucket', '*'),
                             ('kms_key_id', 'arn:aws:kms:us-west-2:123456789012:key/evidence')]:
            with self.subTest(field=field), self.assertRaises(ValueError):
                evidence.validate_config(dict(self.storage, **{field: value}), 'reports', '123456789012', 'us-east-1')


if __name__ == '__main__':
    unittest.main()

#!/usr/bin/env python3
"""Offline fencing/evidence contracts; no IAM propagation or quiescence proof."""
from copy import deepcopy
from datetime import datetime, timezone, timedelta
from io import BytesIO
import importlib.util
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT/'scripts/deployment'), str(ROOT/'modules/ecs_job_broker/lambda')]
import job_fencing as core
import job_fencing_control as runner
import release_coordinator as rc
import release_manifest as rm


def fixture(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), ROOT/f'scripts/tests/{name}.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


foundation = fixture('test-foundation-release')
recovery = fixture('test-job-recovery')
NOW = datetime(2026, 12, 7, 12, tzinfo=timezone.utc)
REFERENCE = {'uri': 'protected://qualified/synthetic', 'sha256': 'e'*64}


class Storage:
    def __init__(self, key):
        self.key, self.objects, self.calls = key, {}, []
        self.fail = None

    def put_object(self, **kwargs):
        self.calls.append(kwargs)
        if self.fail and self.fail(kwargs):
            raise TimeoutError()
        version = 'v' + str(len(self.calls))
        self.objects[(kwargs['Bucket'], kwargs['Key'], version)] = kwargs['Body']
        return {'VersionId': version}

    def get_object(self, Bucket, Key, VersionId):
        return {'Body': BytesIO(self.objects[(Bucket, Key, VersionId)]), 'VersionId': VersionId,
                'ServerSideEncryption': 'aws:kms', 'SSEKMSKeyId': self.key}


class FencingTests(unittest.TestCase):
    def setUp(self):
        self.old = recovery.RecoveryTests()
        self.old.setUp()
        self.old.claimed()
        self.addCleanup(self.old.doCleanups)
        self.target = deepcopy(foundation.TARGET)
        self.app = self.old.target
        self.execution = dict(self.old.execution, workflow_ref='example/platform/.github/workflows/job-fencing.yml@refs/heads/main')
        prefix = 'arn:aws:iam::123456789012:role/job-fencing/unit-dev-job-fencing-'
        arns = {self.target['execution'][k] for k in ('plan_role_arn', 'apply_role_arn')}
        arns.update(self.app['execution'][k] for k in ('plan_role_arn', 'apply_role_arn'))
        arns.update([self.app['artifacts']['upload_role_arn'], self.target['artifacts']['upload_role_arn']])
        self.policy = {'foundation_target': 'dev', 'environments': {'inspect': 'fence-inspect', 'fence': 'fence-install', 'publish': 'evidence-publish'},
                       'roles': {mode: prefix + mode for mode in ('inspect', 'fence', 'publish')},
                       'authorized_user_ids': [44, 55], 'qualification': REFERENCE,
                       'inventory': {'writers': [{'arn': arn, 'role_id': 'AROA' + str(i), 'kind': 'deployment',
                                                  'credential_paths': ['protected OIDC and existing STS'], 'resources': ['registered scope']}
                                                 for i, arn in enumerate(sorted(arns))],
                                     'retained_authorities': [{'arn': 'arn:aws:iam::123456789012:role/Bootstrap', 'role_id': 'AROABOOT', 'purpose': 'trusted recovery administration'}],
                                     'downstream_operations': ['reconcile accepted ECS and Terraform operations']}}
        self.selected = self.select()
        self.iam = Mock(spec=['get_role', 'list_attached_role_policies', 'attach_role_policy'])
        self.roles = {v['arn'].rsplit('/', 1)[1]: {'Arn': v['arn'], 'RoleId': v['role_id'], 'RoleName': v['arn'].rsplit('/', 1)[1]}
                      for v in self.policy['inventory']['writers'] + self.policy['inventory']['retained_authorities']}
        self.attached = set()
        self.iam.get_role.side_effect = lambda RoleName: {'Role': deepcopy(self.roles[RoleName])}
        self.iam.list_attached_role_policies.side_effect = lambda RoleName, **kw: {'AttachedPolicies': [{'PolicyArn': core.policy_arn(self.target)}] if RoleName in self.attached else []}
        def attach(RoleName, PolicyArn):
            self.assertEqual(PolicyArn, core.policy_arn(self.target))
            self.attached.add(RoleName)
            return {'ResponseMetadata': {'RequestId': 'attach-request'}}
        self.iam.attach_role_policy.side_effect = attach
        self.ddb = Mock(spec=['describe_table', 'get_item'])
        self.ddb.describe_table.side_effect = lambda TableName: {'Table': {'TableArn': TableName, 'TableStatus': 'ACTIVE', 'TableId': TableName + '-incarnation'}}
        self.ddb.get_item.side_effect = self.read
        self.storage = Storage(self.target['artifacts']['kms_key_id'])
        self.ecs = Mock(spec=['describe_tasks'])
        self.evidence = {'schema_version': 1, 'scope': {k: self.target[k] for k in ('environment', 'account_id', 'region')},
                         'command': 'fence', 'inventory_sha256': rc.digest(self.policy['inventory']),
                         'control_sha256': rc.digest(core.control_snapshot(self.selected, self.ddb)),
                         'valid_until': (NOW + timedelta(hours=1)).isoformat(), 'references': [REFERENCE], 'source': None}

    def select(self, policy=None, **changes):
        args = dict(raw=rc.canonical({'schema_version': 1, 'targets': {'dev': policy or self.policy}}),
                    foundations=foundation.REGISTRY, applications=recovery.manifest.REGISTRY,
                    registries=[recovery.EMPTY], identifier='dev', execution=self.execution)
        args.update(changes)
        return runner.select_target(**args)

    def read(self, TableName, Key, ConsistentRead):
        self.assertTrue(ConsistentRead)
        pk = Key['pk']['S']
        for item in self.old.model.read().values():
            if item and item['pk'] == pk:
                return {'Item': core.recovery.typed_item(item)}
        return {}

    def packet(self):
        return runner.inspect(self.selected, self.execution, 'fence', self.evidence, self.iam, self.ddb, self.storage, self.ecs, NOW)

    def install(self, packet=None, **changes):
        args = dict(selected=self.selected, execution=self.execution, packet=packet or self.packet(), evidence=self.evidence,
                    iam=self.iam, dynamodb=self.ddb, s3=self.storage, review={'reviewer': {'id': 55}}, clock=lambda: NOW)
        args.update(changes)
        return core.install(**args)

    def test_install_is_not_effective_quiescence(self):
        result = self.install()
        self.assertEqual(result['status'], 'INSTALLATION_COMPLETE')
        self.assertFalse(result['effective_quiescence_established'])
        self.assertTrue(result['receipt_retained'])
        self.assertEqual(self.iam.attach_role_policy.call_args_list[0].kwargs['RoleName'], self.target['execution']['apply_role_arn'].rsplit('/', 1)[1])

    def test_inspect_has_no_write_side_effects(self):
        result = runner.inspect(self.selected, self.execution, 'inspect', None, self.iam, self.ddb, self.storage, self.ecs, NOW)
        self.assertEqual(result['inventory_sha256'], self.evidence['inventory_sha256'])
        self.assertEqual(self.storage.calls, [])
        self.iam.attach_role_policy.assert_not_called()

    def test_current_attachments_do_not_need_repeated_writes(self):
        self.install()
        self.iam.attach_role_policy.reset_mock()
        self.assertEqual(self.install()['status'], 'INSTALLATION_COMPLETE')
        self.iam.attach_role_policy.assert_not_called()

    def test_missing_foundation_writer_rejects_registration(self):
        policy = deepcopy(self.policy)
        policy['inventory']['writers'] = [v for v in policy['inventory']['writers'] if v['arn'] != self.target['execution']['apply_role_arn']]
        with self.assertRaises(rm.ManifestError):
            self.select(policy)

    def test_writer_replacement_rejects_before_mutation(self):
        packet = self.packet()
        self.roles[next(iter(self.roles))]['RoleId'] = 'AROAREPLACED'
        with self.assertRaises(rm.ManifestError):
            self.install(packet)
        self.iam.attach_role_policy.assert_not_called()

    def test_retained_authority_replacement_rejects(self):
        self.roles['Bootstrap']['RoleId'] = 'AROAREPLACED'
        with self.assertRaises(rm.ManifestError):
            self.packet()

    def test_lost_attach_response_stops_and_leaves_fence_installed(self):
        def uncertain(**kwargs):
            self.attached.add(kwargs['RoleName'])
            raise TimeoutError()
        self.iam.attach_role_policy.side_effect = uncertain
        result = self.install()
        self.assertEqual(result['status'], 'PARTIAL_OR_UNKNOWN')
        self.assertEqual(result['roles'][0]['status'], 'UNKNOWN')
        self.assertEqual(len(self.attached), 1)
        self.iam.attach_role_policy.assert_called_once()

    def test_decision_storage_failure_prevents_attach(self):
        self.storage.fail = lambda call: True
        with self.assertRaises(TimeoutError):
            self.install()
        self.iam.attach_role_policy.assert_not_called()

    def test_result_storage_failure_does_not_unfence_or_repeat(self):
        self.storage.fail = lambda call: call['Key'].endswith('/result.json')
        result = self.install()
        self.assertFalse(result['receipt_retained'])
        self.assertEqual(len(self.attached), len(self.policy['inventory']['writers']))
        self.assertEqual(self.iam.attach_role_policy.call_count, len(self.attached))

    def test_expiry_after_intent_prevents_attach(self):
        clock = Mock(side_effect=[NOW] + [NOW + timedelta(hours=2)] * 20)
        result = self.install(clock=clock)
        self.assertEqual(result['status'], 'PARTIAL_OR_UNKNOWN')
        self.iam.attach_role_policy.assert_not_called()

    def test_approval_packet_cannot_be_substituted(self):
        packet = self.packet()
        packet['execution']['run_id'] = 'different'
        with self.assertRaises(rm.ManifestError):
            self.install(packet)
        self.iam.attach_role_policy.assert_not_called()

    def test_changed_control_snapshot_prevents_attach(self):
        packet = self.packet()
        self.ddb.describe_table.side_effect = lambda TableName: {'Table': {'TableArn': TableName, 'TableStatus': 'ACTIVE', 'TableId': 'replacement'}}
        with self.assertRaises(rm.ManifestError):
            self.install(packet)
        self.iam.attach_role_policy.assert_not_called()

    def test_open_admission_rejects_inspection(self):
        self.old.model.rows[self.old.model.identities['gate']]['state'] = 'OPEN'
        with self.assertRaises(rm.ManifestError):
            self.packet()

    def test_absent_table_can_be_reviewed_but_is_not_first_use_proof(self):
        error = RuntimeError()
        error.response = {'Error': {'Code': 'ResourceNotFoundException'}}
        self.ddb.describe_table.side_effect = error
        controls = core.control_snapshot(self.selected, self.ddb)
        self.assertTrue(all(v['table_id'] is None for v in controls))
        self.evidence['control_sha256'] = rc.digest(controls)
        result = self.install()
        self.assertEqual(result['status'], 'INSTALLATION_COMPLETE')
        self.assertFalse(result['effective_quiescence_established'])

    def test_access_denial_is_not_absent_table_evidence(self):
        error = RuntimeError()
        error.response = {'Error': {'Code': 'AccessDeniedException'}}
        self.ddb.describe_table.side_effect = error
        with self.assertRaises(RuntimeError):
            self.packet()
        self.iam.attach_role_policy.assert_not_called()

    def test_partial_failure_keeps_earlier_attachments(self):
        attach = self.iam.attach_role_policy.side_effect
        calls = []
        def fail_second(**kwargs):
            calls.append(kwargs)
            if len(calls) == 2:
                raise TimeoutError()
            return attach(**kwargs)
        self.iam.attach_role_policy.side_effect = fail_second
        result = self.install()
        self.assertEqual(result['status'], 'PARTIAL_OR_UNKNOWN')
        self.assertEqual(len(self.attached), 1)
        self.assertEqual([v['status'] for v in result['roles']], ['ATTACHMENT_OBSERVED', 'UNKNOWN'])

    def test_foreign_source_prefix_and_wrong_encryption_rejected(self):
        self.source_packet()
        ref = self.evidence['source']['capture']
        with self.assertRaises(rm.ManifestError):
            core.read_version(self.storage, self.target['artifacts'], dict(ref, key='other/prefix/a.json'), 'job-recovery-evidence/reports/captures/')
        self.storage.key = 'another-key'
        with self.assertRaises(rm.ManifestError):
            core.read_version(self.storage, self.target['artifacts'], ref, 'job-recovery-evidence/reports/captures/')

    def test_workflow_rerun_and_wrong_ref_rejected(self):
        for changes in ({'run_attempt': 2}, {'workflow_sha': 'a'*40}, {'ref': 'refs/heads/unprotected'}):
            with self.subTest(changes=changes), self.assertRaises(rm.ManifestError):
                self.select(execution=dict(self.execution, **changes))

    def test_fencing_subject_cannot_reuse_deployment_environment(self):
        policy = deepcopy(self.policy)
        policy['environments']['fence'] = self.target['execution']['apply_environment']
        with self.assertRaises(rm.ManifestError):
            self.select(policy)

    def test_single_operator_is_explicit_and_default_requires_independence(self):
        self.assertTrue(self.selected['operator']['require_independent_operator_approval'])
        self.assertFalse(self.select(dict(self.policy, require_independent_operator_approval=False))['operator']['require_independent_operator_approval'])

    def source_packet(self, kind='RUN_TASK_RESPONSE'):
        self.evidence['control_sha256'] = rc.digest(core.control_snapshot(self.selected, self.ddb))
        receipt = self.install()['receipt']
        captured = {k: deepcopy(v) for k, v in self.old.source.items() if k not in {'qualification', 'fence'}}
        app = self.app['application_id']
        capture = core.artifact.put_version(self.storage, self.target['artifacts'], f'job-recovery-evidence/{app}/captures/a.json', rc.canonical(captured), 'application/json')
        self.evidence.update(command='publish-source', source={'application_target': 'reports-dev', 'request_pk': self.old.prepared.request_pk,
                             'kind': kind, 'capture': capture if kind != 'TASK_STOPPED' else None, 'fence_receipt': receipt,
                             'executor_termination': REFERENCE, 'dispatch_resolution': REFERENCE})
        packet = runner.inspect(self.selected, self.execution, 'publish-source', self.evidence, self.iam, self.ddb, self.storage, self.ecs, NOW)
        return packet

    def publish(self, packet):
        return core.publish(self.selected, self.execution, packet, self.evidence, self.iam, self.ddb, self.storage, self.ecs,
                            {'reviewer': {'id': 55}}, clock=lambda: NOW)

    def test_original_launch_source_publishes_exact_version(self):
        result = self.publish(self.source_packet())
        value = core.read_version(self.storage, self.target['artifacts'], result['source'], 'job-recovery-evidence/reports/sources/')
        self.assertEqual(value['response'], self.old.source['response'])
        self.assertEqual(value['qualification'], REFERENCE)
        self.assertEqual(value['fence']['dispatch_id'], 'dispatch-1')
        self.assertFalse(result['execution_allowed'])

    def test_capture_digest_substitution_rejected(self):
        self.source_packet()
        self.evidence['source']['capture']['sha256'] = '0'*64
        with self.assertRaises((rm.ManifestError, core.gates.Rejected)):
            core.prepare_source(self.selected, self.evidence, self.ddb, self.storage, self.ecs)

    def test_capture_wrong_attempt_is_rejected(self):
        self.source_packet()
        self.old.model.rows[self.old.model.identities['request']]['dispatch_id'] = 'another-dispatch'
        with self.assertRaises((rm.ManifestError, core.gates.Rejected)):
            core.prepare_source(self.selected, self.evidence, self.ddb, self.storage, self.ecs)

    def test_removed_fence_prevents_publication(self):
        packet = self.source_packet()
        self.attached.clear()
        with self.assertRaises(rm.ManifestError):
            self.publish(packet)

    def test_missing_task_is_not_stopped_evidence(self):
        self.old.accepted()
        self.ecs.describe_tasks.return_value = {'ResponseMetadata': {'HTTPStatusCode': 200}, 'tasks': [], 'failures': []}
        with self.assertRaises(rm.ManifestError):
            self.source_packet('TASK_STOPPED')

    def test_stopped_source_comes_from_authenticated_task_observation(self):
        self.old.accepted()
        inspected = {'ResponseMetadata': {'HTTPStatusCode': 200, 'RequestId': 'inspection-request',
                                          'HTTPHeaders': {'date': 'Mon, 07 Dec 2026 12:00:00 GMT'}},
                     'tasks': [dict(self.old.task, lastStatus='STOPPED')], 'failures': []}
        published = deepcopy(inspected)
        published['ResponseMetadata'].update(RequestId='publication-request',
                                             HTTPHeaders={'date': 'Mon, 07 Dec 2026 12:01:00 GMT'})
        self.ecs.describe_tasks.side_effect = [inspected, published]
        packet = self.source_packet('TASK_STOPPED')
        result = self.publish(packet)
        value = core.read_version(self.storage, self.target['artifacts'], result['source'], 'job-recovery-evidence/reports/sources/')
        self.assertEqual(value['task']['lastStatus'], 'STOPPED')
        self.assertEqual(value['observation_metadata'], published['ResponseMetadata'])
        self.assertEqual(self.ecs.describe_tasks.call_count, 2)

    def test_stopped_source_rejects_changed_task_data_after_inspection(self):
        self.old.accepted()
        inspected = {'ResponseMetadata': {'HTTPStatusCode': 200, 'RequestId': 'inspection-request'},
                     'tasks': [dict(self.old.task, lastStatus='STOPPED', stoppedReason='Original reason')], 'failures': []}
        published = deepcopy(inspected)
        published['ResponseMetadata']['RequestId'] = 'publication-request'
        published['tasks'][0]['stoppedReason'] = 'Changed reason'
        self.ecs.describe_tasks.side_effect = [inspected, published]
        packet = self.source_packet('TASK_STOPPED')
        writes = len(self.storage.calls)
        with self.assertRaisesRegex(rm.ManifestError, 'STALE_OR_UNFENCED_PUBLICATION'):
            self.publish(packet)
        self.assertEqual(len(self.storage.calls), writes)

    def test_session_policies_preserve_authority_separation(self):
        action = lambda command, mutation: set(runner.session_policy(command, mutation)['Statement'][0]['Action'])
        self.assertIn('iam:AttachRolePolicy', action('fence', True))
        self.assertNotIn('iam:AttachRolePolicy', action('publish-source', True))
        for command in core.COMMANDS:
            self.assertNotIn('s3:PutObject', action(command, False))
        for command in ('fence', 'publish-source'):
            self.assertTrue({'iam:DetachRolePolicy', 'iam:PutRolePolicy', 'dynamodb:UpdateItem', 'ecs:RunTask'}.isdisjoint(action(command, True)))

    def test_workflow_retains_disabled_jobs_and_empty_registry(self):
        text = (ROOT/'.github/workflows/job-fencing.yml').read_text()
        self.assertIn('if: ${{ false }}', text)
        self.assertIn("if: ${{ false && inputs.command != 'inspect' }}", text)
        self.assertIn('environment: ${{ fromJSON(needs.resolve.outputs.selected).operator.environments.inspect }}', text)
        self.assertIn('environment: ${{ needs.resolve.outputs.mutation_environment }}', text)
        self.assertIn('role-to-assume: ${{ steps.select.outputs.mutation_role }}', text)
        self.assertIn('persist-credentials: false', text)
        self.assertNotIn('terraform apply', text)
        self.assertEqual(rm.json_bytes((ROOT/'.github/job-fencing/targets.json').read_bytes())['targets'], {})


if __name__ == '__main__':
    unittest.main()

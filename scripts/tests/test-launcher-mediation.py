#!/usr/bin/env python3
"""Exercise the protected IAM boundary without AWS, Terraform Apply or a network listener."""

from copy import deepcopy
import importlib.util
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch
from urllib.parse import urlencode

from botocore.serialize import create_serializer
from botocore.session import get_session

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts/deployment'))
import job_admission
import job_launchers
import launcher_mediation as mediator
import release_coordinator as rc
import release_manifest as rm


spec = importlib.util.spec_from_file_location('job_tests', ROOT / 'scripts/tests/test-job-release.py')
jobs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(jobs)
art = jobs.control.art
mf = art.mf
old = jobs.old
MODEL = get_session().get_service_model('iam').operation_model('PutRolePolicy')
ARN = 'arn:aws:iam::123456789012:'
WRITER = 'unit-dev-reports-promotion'


def credentials(label):
    return {'AWS_ACCESS_KEY_ID': label, 'AWS_SECRET_ACCESS_KEY': label + '-secret', 'AWS_SESSION_TOKEN': label + '-token'}


class MediationTests(unittest.TestCase):
    def setUp(self):
        self.release = jobs.JobReleaseTests()
        self.release.setUp()
        self.addCleanup(self.release.doCleanups)
        broker = art.BrokerArtifactTests()
        broker.setUp()
        self.addCleanup(broker.doCleanups)
        source = broker.value['source_release']
        source['binding'].update(jobs=self.release.proofs, foundation=self.release.binding['foundation'])
        source['binding_sha256'] = rc.digest(source['binding'])
        broker.package, broker.candidate = art.ba.build(broker.selected, broker.value, art.EXECUTION, broker.vendor)
        self.target = broker.promote()
        self.broker = broker
        self.reader = Mock(spec=['get_role', 'get_role_policy', 'list_role_policies', 'list_attached_role_policies'])
        self.writer = Mock(spec=['put_role_policy', 'meta'])
        self.writer.meta.config.retries = {'total_max_attempts': 1}
        self.writer.put_role_policy.side_effect = self.write
        self.identities = {'read': 'application-plan', 'write': WRITER}
        self.sessions = []
        session = patch('boto3.Session', side_effect=self.session)
        session.start()
        self.addCleanup(session.stop)

    def session(self, **kwargs):
        key = kwargs['aws_access_key_id']
        self.assertEqual(kwargs, dict(aws_access_key_id=key, aws_secret_access_key=key + '-secret',
                                      aws_session_token=key + '-token', region_name='us-east-1'))
        def client(service, config):
            self.sessions.append((key, service))
            self.assertTrue(config.ignore_configured_endpoint_urls)
            self.assertEqual(config.retries['total_max_attempts'], 1)
            if service == 'sts':
                sts = Mock()
                sts.get_caller_identity.return_value = {
                    'Account': '123456789012',
                    'Arn': f'arn:aws:sts::123456789012:assumed-role/{self.identities[key]}/session'}
                return sts
            self.assertEqual(service, 'iam')
            return {'read': self.reader, 'write': self.writer}[key]
        return Mock(client=client)

    def write(self, **kwargs):
        self.reader.get_role_policy.return_value['PolicyDocument'] = json.loads(kwargs['PolicyDocument'])
        return {'ResponseMetadata': {'RetryAttempts': 0, 'HTTPStatusCode': 200, 'RequestId': 'request-1'}}

    def prepare(self, *, rollback=False, registered=False):
        pins = self.target[job_launchers.SELECTION]
        family = pins['report'].rsplit(':', 1)[0]
        pins['report'] = family + (':18' if rollback else ':17')
        previous = deepcopy(pins)
        def report(resources):
            return next(r for r in resources if r.get('index') == 'report')
        before = report(self.broker.deployed(self.target)[0]['root_module']['resources'])
        pins['report'] = family + (':17' if rollback else ':18')
        values, _ = self.broker.deployed(self.target)
        resources = values['root_module']['resources']
        grant = report(resources)
        after = grant['values']
        role_name = after['role']
        boundary = ARN + 'policy/application-runtime/report-launcher-boundary'
        self.target['runtime_permissions_boundary_arns'][role_name] = boundary
        inventory = self.broker.value['inventory']
        role_arn = inventory['jobs']['report']['launcher_role_arn']
        trust = {'Version': '2012-10-17', 'Statement': [{'Effect': 'Allow', 'Action': 'sts:AssumeRole',
                 'Principal': {'AWS': ARN + 'role/unit-dev-reports-job-broker-execution'}}]}
        role = {'arn': role_arn, 'name': role_name, 'unique_id': 'AROA10000000000000000',
                'assume_role_policy': json.dumps(trust), 'managed_policy_arns': [], 'permissions_boundary': boundary,
                'inline_policy': [{'name': after['name'], 'policy': before['values']['policy']}]}
        resources.append({'type': 'aws_iam_role', 'address': 'aws_iam_role.launcher["report"]', 'values': role})
        ledger, = [r for r in resources if r['type'] == 'aws_dynamodb_table']
        ledger.update(address='aws_dynamodb_table.execution_ledger')
        ledger['values']['name'] = ledger['values']['arn'].split('/')[-1]
        changes = [{'type': r['type'], 'address': r['address'], 'mode': 'managed',
                    'change': {'before': before['values'] if r is grant else r['values'], 'after': r['values'],
                               'actions': ['update'] if r is grant else ['no-op']}}
                   for r in resources if 'address' in r]
        self.document = {'complete': True, 'errored': False, 'applyable': True, 'terraform_version': '1.17.1',
                         'planned_values': values, 'resource_changes': changes, 'output_changes': {
                             job_launchers.OUTPUT: {'before': previous, 'after': pins, 'actions': ['update']}}}
        self.reader.get_role.return_value = {'Role': {
            'Arn': role_arn, 'RoleName': role_name, 'RoleId': role['unique_id'], 'AssumeRolePolicyDocument': trust,
            'PermissionsBoundary': {'PermissionsBoundaryType': 'Policy', 'PermissionsBoundaryArn': boundary}}}
        self.reader.list_role_policies.return_value = {'PolicyNames': [after['name']], 'IsTruncated': False}
        self.reader.list_attached_role_policies.return_value = {'AttachedPolicies': [], 'IsTruncated': False}
        self.reader.get_role_policy.return_value = {'RoleName': role_name, 'PolicyName': after['name'],
                                                    'PolicyDocument': json.loads(before['values']['policy'])}
        self.request = dict(RoleName=role_name, PolicyName=after['name'], PolicyDocument=after['policy'])
        self.query = create_serializer('query').serialize_to_request(self.request, MODEL)['body']
        self.body = urlencode(self.query).encode()
        status = dict(mf.status(self.target), jobs=self.release.proofs, publication=old.PUBLICATION)
        prepared = self.broker.protected_plan(self.target, status, self.broker.value['catalog']['admission_generation'])
        prepared['resolved']['origin'] = mf.ORIGIN
        bundle = mf.package(mf.files_for(prepared))
        receipt = {'bucket': self.target['artifacts']['bucket'], 'key': 'plans/reports/123/promotion.zip',
                   'version_id': 'promote-1'}
        manifest = rm.build_manifest(prepared, bundle, receipt)
        executor = dict(rm.executor_binding(prepared), job='promote-launcher')
        self.artifacts = dict(prepared=prepared, manifest=manifest, executor=executor, bundle=bundle,
                              downloaded_object=receipt, package_reader=self.broker.storage)
        release = dict(self.release.binding, source_revision=mf.SOURCE['revision'])
        _, catalog = job_admission.release_catalog(self.target, self.release.f.memory.data['gate'], release)
        self.controls = dict(state_lineage='lineage-1', state_version_id='v1', state_serial=9,
                             state_sha256='3'*64, fence_id='exclusive-1', catalog_sha256=catalog)
        promotion = dict(environment='reports-dev-promotion',
                         workflow_ref='example/platform/.github/workflows/promote.yml@' + 'd'*40)
        self.review = dict(schema_version=1, manifest_sha256=rm.sha256(manifest), executor=executor, promotion=promotion,
                           registration_sha256=None, controls=self.controls, expires_at=100)
        if registered:
            self.release.binding.update(backend={k: self.target['backend'][k] for k in ('bucket','key','region','workspace')},
                                        source_revision=mf.SOURCE['revision'], executor=deepcopy(executor))
            self.release.binding['artifact']['bucket'] = receipt['bucket']
            self.release.record_launcher_stage('register-worker')
            self.review['registration_sha256'] = rc.digest(self.release.stage_snapshot()['operation'])
        self.approve()
        binding, _, _ = mediator.verify_plan(**self.artifacts)
        self.release.binding = binding
        if not registered:
            self.assertEqual(self.release.execute('reserve')['status'], 'COMMITTED')
        self.snapshot = self.release.stage_snapshot()
        self.current = dict(controls=deepcopy(self.controls), promotion=deepcopy(promotion), binding_sha256=rc.digest(binding),
                            operation_id=rc.operation_id(binding), exclusive=True,
                            lock_id='lock-1', target_sha256=rc.digest(self.target))
        self.get_credentials = Mock(return_value=credentials('write'))
        self.params = dict(artifacts=self.artifacts, snapshot=self.snapshot, store=self.release.store,
                           publication_reader=lambda _: old.SSM, job_reader=self.release.reader,
                           observe=lambda: self.current, reader_credentials=credentials('read'),
                           get_promotion_credentials=self.get_credentials, clock=lambda: 99)

    def approve(self):
        self.artifacts['plan_json'] = rc.canonical(self.document)
        self.review['plan_json_sha256'] = rm.sha256(self.artifacts['plan_json'])
        decision = rc.canonical(self.review)
        approval = rm.VerifiedApproval({'uri': 'protected://promotion', 'sha256': rm.sha256(decision)},
                                       self.review['manifest_sha256'], self.review['executor'])
        self.artifacts.update(approval=approval, decision=decision)

    def submit(self, **kwargs):
        return mediator.mediate(self.body, **{**self.params, **kwargs})

    def interrupt_claim(self):
        self.release.record_stage_outcome(self.release.binding, self.release.stage_status(),
                                          execution_status='UNKNOWN', terraform_exit_code=None, acceptance='UNKNOWN')

    def interrupt_during_observation(self, observation):
        # The fence and lock have not changed. The outcome reporter independently
        # recorded an interruption while the mediator was waiting for their read.
        reads = 0
        def observe():
            nonlocal reads
            reads += 1
            if reads == observation:
                self.interrupt_claim()
            return self.current
        result = self.submit(observe=observe)
        self.assertEqual(self.release.stage_status()['state'], 'RECOVERY_REQUIRED')
        self.assertEqual(self.release.competing_release()['reason'], 'ENVIRONMENT_BUSY')
        self.assertFalse(result['execution_allowed'])
        return result

    def test_interrupted_claim_blocks_credential_acquisition(self):
        self.prepare()
        result = self.interrupt_during_observation(2)
        self.get_credentials.assert_not_called()
        self.assertEqual(result['reason'], 'CLAIM_RECHECK_FAILED')
        self.writer.put_role_policy.assert_not_called()

    def test_interruption_during_final_control_read_prevents_write(self):
        self.prepare(registered=True)
        result = self.interrupt_during_observation(3)
        self.writer.put_role_policy.assert_not_called()
        self.assertEqual(result['reason'], 'PRE_WRITE_CHECK_FAILED')

    def test_interruption_during_readback_prevents_verified_receipt(self):
        self.prepare()
        result = self.interrupt_during_observation(4)
        self.writer.put_role_policy.assert_called_once()
        self.assertEqual(result['status'], 'RECOVERY_REQUIRED')
        self.assertEqual(result['reason'], 'READBACK_UNCONFIRMED')

    def restart(self):
        # Drop the in-process store and its callbacks. Only persisted records
        # and the separately observed job controls survive this simulation.
        records = rc.read_json(rc.canonical(list(self.release.store.records.values())))
        self.release.store = jobs.AtomicStore(records, self.release.f.memory.data)
        self.params['store'] = self.release.store
        return self.release.stage_snapshot()

    def assert_held_without_replay(self, state):
        reviewed = self.restart()
        status = self.release.stage_status()
        self.assertEqual(status['state'], state)
        self.assertEqual(status['active_operation_id'], rc.operation_id(self.release.binding))
        self.assertFalse(status['execution_allowed'])
        calls = self.get_credentials.call_count
        for snapshot in (self.snapshot, reviewed):
            self.assertEqual(self.submit(snapshot=snapshot)['status'], 'REJECTED')
        self.assertEqual(self.get_credentials.call_count, calls)
        self.assertFalse(self.release.execute('claim-execution')['execution_allowed'])
        self.assertEqual(self.release.stage_command('cancel-before-execution', reviewed)['status'], 'REJECTED')
        self.assertEqual(self.release.competing_release()['reason'], 'ENVIRONMENT_BUSY')
        self.assertEqual(self.release.stage_snapshot(), reviewed)
        self.assertEqual(self.release.f.memory.data['gate']['state'], 'CLOSED')
        return reviewed

    def test_process_stops_after_claim_before_credentials(self):
        self.prepare(registered=True)
        self.get_credentials.side_effect = SystemExit('process stopped')
        with self.assertRaises(SystemExit):
            self.submit()
        reviewed = self.assert_held_without_replay('EXECUTION_CLAIMED')
        self.assertEqual(reviewed['operation']['registration'], self.snapshot['operation'])
        for field in ('executor_fenced', 'effects_reconciled', 'fence_maintained'):
            with self.subTest(field=field), self.assertRaisesRegex(rm.ManifestError, 'RECOVERY_NOT_ESTABLISHED'):
                self.release.recovery_operator(**{field: False})
        self.assertEqual(self.release.stage_snapshot(), reviewed)
        result = self.release.recovery_operator().mutate()['result']
        self.assertEqual(result['outcome'], 'RECOVERED')
        self.assertFalse(result['execution_allowed'])
        self.assertIsNone(result['active_operation_id'])
        self.writer.put_role_policy.assert_not_called()

    def test_lost_ack_after_iam_changed_and_lost_recovery_ack_never_repeat_the_write(self):
        self.prepare(registered=True)
        original = deepcopy(self.reader.get_role_policy.return_value)
        def apply_then_disconnect(**kwargs):
            self.write(**kwargs)
            raise TimeoutError('response lost after IAM applied the update')
        self.writer.put_role_policy.side_effect = apply_then_disconnect
        result = self.submit()
        self.assertEqual(result['reason'], 'WRITE_UNCONFIRMED')
        self.assertEqual(self.reader.get_role_policy.return_value['PolicyDocument'],
                         json.loads(self.request['PolicyDocument']))
        # Even if reconciliation restores the old policy, a replay must fail
        # on the durable claim, independently of the IAM before-image check.
        self.reader.get_role_policy.return_value = original
        self.assert_held_without_replay('EXECUTION_CLAIMED')
        self.interrupt_claim()
        reviewed = self.assert_held_without_replay('RECOVERY_REQUIRED')
        self.assertNotEqual(self.release.stage_command('accept-release', reviewed,
                            evidence=self.release.acceptance(reviewed))['status'], 'COMMITTED')
        operator = self.release.recovery_operator()
        self.release.store.lose_ack = True
        receipt = operator.mutate()
        self.assertEqual(receipt['result']['status'], 'UNCERTAIN')
        self.assertFalse(receipt['execution_allowed'])
        self.assertEqual(len(self.release.store.actions), 1)
        recovered = self.restart()
        self.assertEqual(self.release.stage_status()['outcome'], 'RECOVERED')
        self.assertIsNone(recovered['operation']['release_acceptance'])
        self.assertEqual(recovered['operation']['registration'], self.snapshot['operation'])
        self.assertEqual(self.release.competing_release()['status'], 'COMMITTED')
        newer = self.release.stage_snapshot()
        self.assertEqual(operator.mutate(store=self.release.store)['result']['reason'], 'REVIEWED_SNAPSHOT_CHANGED')
        self.assertEqual(self.submit()['status'], 'REJECTED')
        self.assertEqual(self.release.stage_snapshot(), newer)
        self.assertEqual(self.release.f.memory.data['gate']['state'], 'CLOSED')
        self.writer.put_role_policy.assert_called_once_with(**self.request)

    def test_verified_iam_write_without_confirmed_state_cannot_complete_the_release(self):
        self.prepare()
        receipt = self.submit()
        self.assertEqual(receipt['status'], 'WRITE_VERIFIED')
        claimed = self.assert_held_without_replay('EXECUTION_CLAIMED')
        for command in ('record-outcome', 'accept-release'):
            result = self.release.stage_command(command, claimed, evidence=receipt)
            self.assertNotEqual(result['status'], 'COMMITTED')
        self.assertEqual(self.release.stage_snapshot(), claimed)
        # An interruption report commits while a recovery decision is in flight.
        operator = self.release.recovery_operator()
        def interrupt():
            self.release.store.before_commit = None
            self.interrupt_claim()
        self.release.store.before_commit = interrupt
        self.assertEqual(operator.mutate()['result']['reason'], 'CONDITIONAL_WRITE_REJECTED')
        self.assert_held_without_replay('RECOVERY_REQUIRED')
        self.assertEqual(self.release.recovery_operator().mutate()['result']['outcome'], 'RECOVERED')
        self.writer.put_role_policy.assert_called_once()

    def test_verified_write_then_separate_stage_and_release_acceptance_survive_restart(self):
        self.prepare(registered=True)
        receipt = self.submit()
        self.assertEqual(receipt['status'], 'WRITE_VERIFIED')
        # Simulate the protected host separately verifying persisted state.
        evidence = {'uri': 'protected://state-check', 'sha256': rc.digest({'receipt': receipt, 'state_version': 'v2'})}
        self.release.record_stage_outcome(self.release.binding, receipt, reference=evidence)
        reviewed = self.assert_held_without_replay('STAGE_SUCCEEDED')
        self.assertEqual(reviewed['operation']['evidence']['reference'], evidence)
        decision = self.release.acceptance(reviewed)
        result = self.release.stage_command('accept-release', reviewed, evidence=decision)
        self.assertEqual(result['outcome'], 'SUCCEEDED')
        self.assertFalse(result['execution_allowed'])
        self.assertIsNone(self.restart()['environment']['active_operation_id'])
        self.assertEqual(self.release.stage_status()['outcome'], 'SUCCEEDED')
        self.assertEqual(self.release.f.memory.data['gate']['state'], 'CLOSED')
        self.writer.put_role_policy.assert_called_once_with(**self.request)

    def test_exact_provider_request_uses_fresh_claim_and_separate_iam_sessions(self):
        self.prepare()
        result = self.submit()
        self.assertEqual(result['status'], 'WRITE_VERIFIED', result)
        self.assertFalse(result['execution_allowed'])
        self.assertEqual(self.sessions, [('read', 'sts'), ('read', 'iam'), ('write', 'sts'), ('write', 'iam')])
        self.get_credentials.assert_called_once_with()
        self.writer.put_role_policy.assert_called_once_with(**self.request)
        self.assertEqual(self.reader.get_role_policy.call_count, 3)
        self.assertEqual(self.release.stage_status()['state'], 'EXECUTION_CLAIMED')
        self.assertEqual(self.release.competing_release()['reason'], 'ENVIRONMENT_BUSY')
        self.assertEqual(self.submit()['status'], 'REJECTED')
        self.writer.put_role_policy.assert_called_once()

    def test_reviewed_rollback_consumes_registration_once(self):
        self.prepare(registered=True, rollback=True)
        result = self.submit()
        self.assertEqual(result['status'], 'WRITE_VERIFIED', result)
        self.assertNotEqual(result['execution_claim_id'], self.snapshot['operation']['execution_claim_id'])
        self.assertEqual(self.release.stage_snapshot()['operation']['registration'], self.snapshot['operation'])
        self.writer.put_role_policy.assert_called_once_with(**self.request)

    def test_duplicate_unknown_malformed_or_substituted_query_is_never_signed(self):
        self.prepare()
        policy = json.loads(self.query['PolicyDocument'])
        policy['Statement'][0]['Resource'] = '*'
        bad = [self.body + b'&RoleName=other', self.body + b'&extra=value', b'', b'%ff', b'%XX',
               b'RoleName=' + b'a'*65536, self.query, self.body.replace(b'&Version=', b'&RoleName=')]
        for key, value in [('Version', 'other'), ('Action', 'DeleteRolePolicy'), ('RoleName', 'other'),
                           ('PolicyName', 'second'), ('PolicyDocument', json.dumps(policy)),
                           ('PolicyDocument', '{"Version":"duplicate",' + self.request['PolicyDocument'][1:]),
                           ('PolicyDocument', '{'), ('Endpoint', 'https://invalid.example')]:
            bad.append(urlencode({**self.query, key: value}).encode())
        for index, body in enumerate(bad):
            with self.subTest(index=index):
                result = mediator.mediate(body, **self.params)
                self.assertEqual(result['status'], 'REJECTED')
                self.assertEqual(self.release.stage_snapshot(), self.snapshot)
        self.assertFalse(self.sessions)
        self.get_credentials.assert_not_called()
        self.writer.put_role_policy.assert_not_called()

    def test_equivalent_wire_format_is_rebuilt_from_reviewed_bytes(self):
        self.prepare()
        pretty = json.dumps(json.loads(self.request['PolicyDocument']), indent=2, sort_keys=True)
        self.body = urlencode(dict(self.query, PolicyDocument=pretty)).encode()
        self.assertNotEqual(self.request['PolicyDocument'], pretty)
        self.assertEqual(self.submit()['status'], 'WRITE_VERIFIED')
        self.writer.put_role_policy.assert_called_once_with(**self.request)

    def test_approval_is_specific_to_the_promotion_job_and_exact_artifacts(self):
        self.prepare()
        ordinary = rm.executor_binding(self.artifacts['prepared'])
        ordinary_review = rm.VerifiedApproval(old.REFERENCE, self.review['manifest_sha256'], ordinary)
        for key, value in [('executor', ordinary), ('approval', ordinary_review),
                           ('decision', self.artifacts['decision'] + b' '),
                           ('plan_json', self.artifacts['plan_json'] + b' '),
                           ('manifest', self.artifacts['manifest'] + b' '),
                           ('bundle', self.artifacts['bundle'] + b' '),
                           ('downloaded_object', dict(self.artifacts['downloaded_object'], version_id='latest'))]:
            with self.subTest(key=key):
                self.assertEqual(self.submit(artifacts={**self.artifacts, key: value})['status'], 'REJECTED')
        with self.assertRaisesRegex(rm.ManifestError, 'APPROVAL_BINDING_MISMATCH'):
            rm.verify_release(**{k: self.artifacts[k] for k in ('prepared','approval','executor','bundle','downloaded_object')},
                              manifest_bytes=self.artifacts['manifest'])
        self.assertEqual(self.release.stage_snapshot(), self.snapshot)
        self.assertFalse(self.sessions)

    def test_even_an_approved_plan_requires_isolated_complete_promotion_and_exact_catalog(self):
        self.prepare()
        saved = deepcopy(self.document)
        for key, value in [('applyable', False), ('errored', True), ('complete', False),
                           ('deferred_changes', [{}]), ('action_invocations', [{}]),
                           ('resource_drift', [{'mode': 'managed'}]), ('terraform_version', 'other')]:
            with self.subTest(key=key):
                self.document = {**saved, key: value}
                self.approve()
                with self.assertRaises(rm.ManifestError):
                    mediator.verify_plan(**self.artifacts)
        self.document = saved
        self.controls['catalog_sha256'] = '9'*64
        self.approve()
        with self.assertRaisesRegex(rm.ManifestError, 'INVALID_PROMOTION_CONTROLS'):
            mediator.verify_plan(**self.artifacts)

    def test_changed_controls_stale_authority_or_unavailable_iam_inventory_cannot_claim(self):
        self.prepare()
        changed = [dict(self.current, **{k: v}) for k, v in (
            ('lock_id', ''), ('exclusive', False), ('operation_id', '0'*64),
            ('binding_sha256', '0'*64), ('target_sha256', '0'*64))]
        for key in self.controls:
            changed.append(dict(self.current, controls={**self.controls, key: 'changed'}))
        for observed in changed:
            self.assertEqual(self.submit(observe=lambda: observed)['status'], 'REJECTED')
        for override in [dict(clock=lambda: 100),
                         dict(publication_reader=lambda _: dict(old.SSM, Version=8)),
                         dict(snapshot=dict(self.snapshot, environment=old.environment()))]:
            self.assertEqual(self.submit(**override)['status'], 'REJECTED')
        self.reader.list_role_policies.return_value['IsTruncated'] = True
        self.assertEqual(self.submit()['status'], 'REJECTED')
        self.assertEqual(self.release.stage_snapshot(), self.snapshot)
        self.assertNotIn(('write', 'sts'), self.sessions)
        self.get_credentials.assert_not_called()

    def test_promotion_requires_matching_pinned_reusable_workflow_and_separate_environment(self):
        self.prepare()
        approved = deepcopy(self.review['promotion'])
        for key, value in [('workflow_ref', approved['workflow_ref'].split('@')[0] + '@refs/heads/main'),
                           ('workflow_ref', 'other/repo/.github/workflows/promote.yml@' + 'e'*40),
                           ('environment', self.target['execution']['apply_environment'].upper())]:
            self.review['promotion'] = dict(approved, **{key: value})
            self.approve()
            with self.assertRaisesRegex(rm.ManifestError, 'INVALID_PROMOTION_IDENTITY'):
                mediator.verify_plan(**self.artifacts)
        self.review['promotion'] = approved
        self.approve()
        self.current['promotion']['workflow_ref'] = approved['workflow_ref'].replace('d'*40, 'e'*40)
        self.assertEqual(self.submit()['status'], 'REJECTED')
        self.get_credentials.assert_not_called()
        self.assertEqual(self.release.stage_snapshot(), self.snapshot)

    def test_shared_credentials_are_rejected_before_writer_session(self):
        self.prepare()
        self.get_credentials.return_value = credentials('read')
        self.assertEqual(self.submit()['reason'], 'WRITER_UNAVAILABLE')
        self.assertEqual(self.sessions, [('read', 'sts'), ('read', 'iam')])
        self.writer.put_role_policy.assert_not_called()

    def test_credential_substitution_cannot_reuse_the_application_or_reader_identity(self):
        self.prepare()
        self.identities['read'] = 'application-apply'
        self.assertEqual(self.submit()['status'], 'REJECTED')
        self.assertEqual(self.release.stage_snapshot(), self.snapshot)
        self.identities.update(read='application-plan', write='application-plan')
        self.assertEqual(self.submit()['status'], 'RECOVERY_REQUIRED')
        self.assertEqual(self.release.stage_status()['state'], 'EXECUTION_CLAIMED')
        self.assertNotIn(('write', 'iam'), self.sessions)
        self.writer.put_role_policy.assert_not_called()

    def test_changed_registration_or_lost_claim_ack_cannot_open_signer(self):
        self.prepare(registered=True)
        self.review['registration_sha256'] = '5'*64
        self.approve()
        self.assertEqual(self.submit()['status'], 'REJECTED')
        self.assertEqual(self.release.stage_snapshot(), self.snapshot)
        self.review['registration_sha256'] = rc.digest(self.snapshot['operation'])
        self.approve()
        self.release.store.lose_ack = True
        self.assertEqual(self.submit()['status'], 'RECOVERY_REQUIRED')
        self.release.store.lose_ack = False
        self.assertEqual(self.submit()['status'], 'REJECTED')
        self.assertNotIn(('write', 'sts'), self.sessions)
        self.get_credentials.assert_not_called()
        self.assertEqual(self.release.stage_status()['state'], 'EXECUTION_CLAIMED')

    def test_two_mediators_contend_for_one_durable_claim(self):
        self.prepare(registered=True)
        def win():
            self.release.store.before_commit = None
            self.assertEqual(self.submit()['status'], 'WRITE_VERIFIED')
        self.release.store.before_commit = win
        loser = self.submit()
        self.assertEqual(loser['status'], 'REJECTED')
        self.assertFalse(loser['execution_allowed'])
        self.writer.put_role_policy.assert_called_once_with(**self.request)
        self.assertEqual(self.sessions.count(('write', 'sts')), 1)
        self.get_credentials.assert_called_once_with()

    def test_recheck_between_claim_and_write_catches_replaced_role(self):
        self.prepare()
        def replace():
            self.reader.get_role.return_value['Role']['RoleId'] = 'replacement'
        self.release.store.before_commit = replace
        self.assertEqual(self.submit()['status'], 'RECOVERY_REQUIRED')
        self.writer.put_role_policy.assert_not_called()
        self.assertEqual(self.release.stage_status()['state'], 'EXECUTION_CLAIMED')

    def test_lock_change_after_claim_blocks_write(self):
        self.prepare()
        observe = Mock(side_effect=[self.current, dict(self.current, lock_id='other')])
        self.assertEqual(self.submit(observe=observe)['status'], 'RECOVERY_REQUIRED')
        self.get_credentials.assert_not_called()
        self.writer.put_role_policy.assert_not_called()

    def test_expiry_while_claiming_blocks_credential_acquisition(self):
        self.prepare()
        clock = Mock(side_effect=[99, 100])
        self.assertEqual(self.submit(clock=clock)['reason'], 'CLAIM_RECHECK_FAILED')
        self.get_credentials.assert_not_called()
        self.writer.put_role_policy.assert_not_called()

    def test_changed_publication_after_claim_blocks_write(self):
        self.prepare()
        publication = Mock(side_effect=[old.SSM, dict(old.SSM, Version=8)])
        self.assertEqual(self.submit(publication_reader=publication)['reason'], 'PRE_WRITE_CHECK_FAILED')
        self.writer.put_role_policy.assert_not_called()

    def test_changed_accounting_blocks_the_atomic_claim(self):
        self.prepare()
        self.release.store.before_commit = lambda: self.release.f.memory.data['accounting'].update(occupied_slots=1)
        self.assertEqual(self.submit()['status'], 'REJECTED')
        self.assertEqual(self.release.stage_snapshot(), self.snapshot)
        self.assertNotIn(('write', 'sts'), self.sessions)

    def test_retry_capable_writer_is_refused(self):
        self.prepare()
        self.writer.meta.config.retries['total_max_attempts'] = 2
        self.assertEqual(self.submit()['status'], 'RECOVERY_REQUIRED')
        self.writer.put_role_policy.assert_not_called()

    def test_lost_write_ack_redacts_errors_and_replay_cannot_repeat_a_write(self):
        self.prepare()
        self.writer.put_role_policy.side_effect = TimeoutError('write-secret ' + self.request['PolicyDocument'])
        result = self.submit()
        self.assertEqual(result['status'], 'RECOVERY_REQUIRED')
        self.assertNotIn('write-secret', str(result))
        self.assertNotIn('Statement', str(result))
        self.assertEqual(self.submit()['status'], 'REJECTED')
        self.assertEqual(self.submit(snapshot=self.release.stage_snapshot())['status'], 'REJECTED')
        self.writer.put_role_policy.assert_called_once()
        self.assertEqual(self.release.stage_status()['state'], 'EXECUTION_CLAIMED')
        self.assertEqual(self.release.competing_release()['reason'], 'ENVIRONMENT_BUSY')

    def test_unverified_readback_does_not_report_success_or_release_the_owner(self):
        self.prepare()
        self.writer.put_role_policy.side_effect = None
        self.writer.put_role_policy.return_value = {'ResponseMetadata': dict(old.ACK['ResponseMetadata'], RequestId='ack')}
        result = self.submit()
        self.assertEqual(result['status'], 'RECOVERY_REQUIRED')
        self.assertFalse(result['execution_allowed'])
        self.writer.put_role_policy.assert_called_once()
        self.assertEqual(self.release.stage_status()['state'], 'EXECUTION_CLAIMED')
        self.assertEqual(self.release.f.memory.data['gate']['state'], 'CLOSED')

    def test_retried_acknowledgement_cannot_produce_a_verified_receipt(self):
        self.prepare()
        def retried(**kwargs):
            response = self.write(**kwargs)
            response['ResponseMetadata']['RetryAttempts'] = 1
            return response
        self.writer.put_role_policy.side_effect = retried
        result = self.submit()
        self.assertEqual(result['reason'], 'WRITE_UNCONFIRMED')
        self.assertEqual(result['status'], 'RECOVERY_REQUIRED')
        self.writer.put_role_policy.assert_called_once()
        self.assertEqual(self.release.stage_status()['state'], 'EXECUTION_CLAIMED')

    def test_lost_exclusivity_after_acknowledgement_prevents_verified_receipt(self):
        self.prepare()
        observe = Mock(side_effect=[self.current]*3 + [dict(self.current, exclusive=False)])
        result = self.submit(observe=observe)
        self.assertEqual(result['status'], 'RECOVERY_REQUIRED')
        self.assertEqual(result['reason'], 'READBACK_UNCONFIRMED')
        self.writer.put_role_policy.assert_called_once()
        self.assertEqual(self.release.stage_status()['state'], 'EXECUTION_CLAIMED')


if __name__ == '__main__':
    unittest.main()

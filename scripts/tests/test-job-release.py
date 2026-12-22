#!/usr/bin/env python3
"""Release/job integration contracts. Synthetic clients make no AWS calls."""
from copy import deepcopy
from datetime import timedelta
import importlib.util
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import boto3
from boto3.dynamodb.types import TypeDeserializer
from botocore.config import Config
from botocore.exceptions import ClientError
from botocore.stub import ANY, Stubber

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts/deployment'))
import job_release as jobs
import job_admission as gate
import release_coordinator as rc
import release_manifest as rm
import application_release_plan as plan
import application_release_apply as apply
import foundation_release as foundation


def fixture(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), ROOT / f'scripts/tests/{name}.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

control = fixture('test-job-admission-control')
old = control.old


class AtomicStore(rc.MemoryStore):
    """Small deterministic race model, not an emulator of DynamoDB isolation."""
    def __init__(self, records, remote):
        super().__init__(records)
        self.remote, self.actions, self.before_commit, self.lose_ack = remote, [], None, False

    def commit(self, before, after, checks=()):
        self.actions.append(deepcopy(checks))
        if self.before_commit:
            self.before_commit()
        deserialize = TypeDeserializer().deserialize
        for action in checks:
            condition = action['ConditionCheck']
            key = condition['Key']['pk']['S']
            record = next((r for r in self.remote.values() if isinstance(r, dict) and r.get('pk') == key), None)
            if condition['ConditionExpression'].startswith('attribute_not_exists'):
                if record is not None:
                    raise rc.StoreRejected('CONDITION_FAILED')
                continue
            if record is None:
                raise rc.StoreRejected('CONDITION_FAILED')
            for clause in condition['ConditionExpression'].split(' AND '):
                name, _, value = clause.split()
                if record.get(condition['ExpressionAttributeNames'][name]) != rc._plain(deserialize(condition['ExpressionAttributeValues'][value])):
                    raise rc.StoreRejected('CONDITION_FAILED')
        super().commit(before, after)
        if self.lose_ack:
            raise rc.StoreUncertain('lost acknowledgement')


class JobReleaseTests(unittest.TestCase):
    def setUp(self):
        self.f = control.ControlTests(); self.f.setUp(); self.addCleanup(self.f.doCleanups)
        self.f.drain()
        self.selected = self.f.selected
        self.policies = {'schema_version': 1, 'targets': {'reports-dev': {'mode': 'DRAINED'}}}
        self.specs = self.select()
        self.client = Mock()
        self.client.meta = SimpleNamespace(region_name='us-east-1', config=SimpleNamespace(retries={'total_max_attempts': 1}))
        self.client.describe_table.side_effect = self.f.describe
        self.client.scan.return_value = {'Items': []}
        def read(**request):
            records = {r['pk']: r for r in self.f.memory.data.values() if isinstance(r, dict) and 'pk' in r}
            return {'Responses': [{'Item': {k: gate.typed(v) for k, v in records[action['Get']['Key']['pk']['S']].items()}}
                                  if action['Get']['Key']['pk']['S'] in records else {} for action in request['TransactItems']]}
        self.client.transact_get_items.side_effect = read
        self.proofs = jobs.observe(self.specs, self.client, now=control.NOW)[0]
        self.binding = old.binding(); self.binding['jobs'] = deepcopy(self.proofs)
        self.store = AtomicStore([old.environment()], self.f.memory.data)
        self.reader = jobs.condition_reader(self.specs, self.client, old.SCOPE, clock=lambda: control.NOW)

    def select(self, *, foundation_scope=False, applications=None, policies=None, controllers=None):
        return jobs.select(self.selected, applications or self.f.apps, controllers or self.f.registry,
                           rc.canonical(policies or self.policies), foundation=foundation_scope)

    def execute(self, command, binding=None, reader=True):
        binding = binding or self.binding
        ctx = rc.TrustedContext(old.SCOPE, old.PARAMETER, frozenset({'reserve', 'claim-execution', 'status'}), binding)
        return rc.Coordinator(self.store, ctx, lambda _: old.SSM, job_reader=self.reader if reader else None).execute(command, binding=binding)

    def first_install(self, *, foundation_scope=False, absent_gate=False):
        self.selected = deepcopy(self.selected)
        self.selected['resolved']['configuration'].pop('broker_artifact')
        self.f.target = self.selected['resolved']['configuration']
        self.f.apps = rc.canonical({'schema_version': 1, 'targets': {'reports-dev': self.f.target}})
        self.policies['targets']['reports-dev'] = {'mode': 'FIRST_INSTALL', 'evidence': {
            'first_use': True, 'history_intact': True, 'writers_fenced': True,
            'provenance': 'Independent creation records and writer fence.',
            'valid_until': (control.NOW + timedelta(hours=1)).isoformat(), 'references': [old.REFERENCE]}}
        self.specs = self.select(foundation_scope=foundation_scope)
        original = self.f.describe
        def describe(**request):
            if request['TableName'] == self.f.tables['ledger']['table_arn'] or absent_gate:
                raise ClientError({'Error': {'Code': 'ResourceNotFoundException'}}, 'DescribeTable')
            return original(**request)
        self.client.describe_table.side_effect = describe
        self.f.memory.data['gate'] = None; self.f.memory.data['accounting'] = None
        return jobs.observe(self.specs, self.client, now=control.NOW)

    def test_reserve_and_claim_each_include_gate_and_accounting(self):
        self.assertEqual(self.execute('reserve')['status'], 'COMMITTED')
        self.assertEqual(self.execute('claim-execution')['status'], 'EXECUTION_GRANTED')
        self.assertEqual([len(actions) for actions in self.store.actions], [2, 2])
        self.assertEqual(self.client.transact_get_items.call_count, 3)
        self.assertEqual(self.store.records['ENVIRONMENT']['active_operation_id'], rc.operation_id(self.binding))

    def test_gate_opening_between_observation_and_reservation_cannot_acquire_owner(self):
        self.store.before_commit = lambda: self.f.memory.data['gate'].update(state='OPEN', closure=None)
        self.assertEqual(self.execute('reserve')['status'], 'REJECTED')
        self.assertIsNone(self.store.records['ENVIRONMENT']['active_operation_id'])

    def test_only_a_committed_claim_supersedes_its_own_application(self):
        previous = {'billing': '1' * 64, 'reports': '2' * 64}
        self.store.records['ENVIRONMENT']['job_execution_claims'] = deepcopy(previous)
        self.assertEqual(self.execute('reserve')['status'], 'COMMITTED')
        self.assertEqual(self.store.records['ENVIRONMENT']['job_execution_claims'], previous)
        self.assertEqual(self.execute('claim-execution')['status'], 'EXECUTION_GRANTED')
        self.assertEqual(self.store.records['ENVIRONMENT']['job_execution_claims'],
                         dict(previous, reports=rc.operation_id(self.binding)))

    def test_malformed_claim_inventory_prevents_reservation(self):
        for claims in (None, [], {'reports': 'invalid'}, {'': '1' * 64}):
            with self.subTest(claims=claims):
                self.store.records['ENVIRONMENT']['job_execution_claims'] = claims
                self.assertEqual(self.execute('reserve')['reason'], 'INVALID_INPUT_OR_RECORD')
                self.assertFalse(self.store.actions)

    def record_launcher_stage(self, **outcome):
        # Model an independently approved intermediate executor. A successful
        # promotion still awaits release verification. Ordinary terminal Apply
        # remains covered separately by the two-release test below.
        self.binding['executor']['job'] = 'promote-launcher'
        self.assertEqual(self.execute('reserve')['status'], 'COMMITTED')
        claim = self.execute('claim-execution')
        self.assertEqual(claim['status'], 'EXECUTION_GRANTED')
        self.assertTrue(claim['execution_allowed'])
        release = old.CoordinatorTests()
        release.setUp()
        release.binding = deepcopy(self.binding)
        evidence = release.evidence(claim, **outcome)
        coordinator = release.coordinator(store=self.store, evidence=evidence)
        coordinator.job_reader = self.reader
        result = coordinator.execute('record-outcome', binding=self.binding, evidence=evidence,
                                     execution_claim_id=claim['execution_claim_id'])
        self.assertEqual(result['status'], 'COMMITTED', result)
        self.assertFalse(result['execution_allowed'])
        return result

    def competing_release(self):
        # Same target, publication and drained closure, separately approved plan.
        other = deepcopy(self.binding)
        other['executor'].update(run_id='457', job='apply')
        other['artifact'].update(version_id='second-plan', plan_sha256='9'*64, bundle_sha256='8'*64)
        self.assertNotEqual(rc.operation_id(other), rc.operation_id(self.binding))
        return self.execute('reserve', binding=other)

    def test_launcher_stage_success_keeps_ownership_until_release_acceptance(self):
        self.record_launcher_stage()
        # Read through a fresh coordinator, independent of the write response.
        status = self.execute('status')
        self.assertEqual(status['status'], 'OBSERVED')
        self.assertEqual(status['active_operation_id'], rc.operation_id(self.binding))
        self.assertFalse(self.execute('claim-execution')['execution_allowed'])

    def test_competing_plan_cannot_reserve_after_launcher_stage_success(self):
        self.record_launcher_stage()
        before = deepcopy(self.store.records)
        other = self.competing_release()
        self.assertEqual((other['status'], other['reason']), ('REJECTED', 'ENVIRONMENT_BUSY'))
        self.assertEqual(self.store.records, before)

    def test_uncertain_launcher_stage_keeps_owner_and_blocks_replay_and_competitors(self):
        result = self.record_launcher_stage(execution_status='UNKNOWN', terraform_exit_code=None, acceptance='UNKNOWN')
        self.assertEqual(result['state'], 'RECOVERY_REQUIRED')
        self.assertEqual(self.store.records['ENVIRONMENT']['active_operation_id'], rc.operation_id(self.binding))
        self.assertFalse(self.execute('claim-execution')['execution_allowed'])
        self.assertEqual(self.competing_release()['reason'], 'ENVIRONMENT_BUSY')

    def test_superseded_success_cannot_reopen_the_same_drained_closure(self):
        # Both releases use the same source, catalog and closure. Only the
        # accepted operation and saved plan change. Keep the first review.
        release = old.CoordinatorTests()
        release.setUp()
        release.store = self.store
        release.binding = deepcopy(self.f.operation['binding'])
        release.binding['jobs'] = deepcopy(self.proofs)

        def execute(command, **kwargs):
            coordinator = release.coordinator(evidence=kwargs.get('evidence'))
            coordinator.job_reader = self.reader
            return coordinator.execute(command, binding=release.binding, **kwargs)

        def succeed():
            self.assertEqual(execute('reserve')['status'], 'COMMITTED')
            claim = execute('claim-execution')
            self.assertEqual(claim['status'], 'EXECUTION_GRANTED')
            result = execute('record-outcome', execution_claim_id=claim['execution_claim_id'],
                             evidence=release.evidence(claim))
            self.assertEqual(result['outcome'], 'SUCCEEDED')
            self.f.memory.data['environment'] = deepcopy(self.store.records['ENVIRONMENT'])
            return self.store.records['OPERATION#' + claim['operation_id']]

        first = succeed()
        self.f.operation = self.f.memory.data['operation'] = first
        self.f.open_binding = control.runner.reviewed_deployment(
            self.selected, self.f.memory.data, self.f.evidence('open'), 'token', self.f.github)
        self.f.memory.data['catalog'] = self.f.approved_catalog()
        self.assertEqual(control.runner.deployment_binding(
            self.selected, self.f.memory.data, self.f.evidence('open'), 'token', self.f.github), self.f.open_binding)
        with patch.object(self.f, 'memory', deepcopy(self.f.memory)):
            self.assertEqual(self.f.execute('open')['status'], 'COMMITTED')
        release.binding['executor']['run_id'] = '457'
        release.binding['artifact'].update(version_id='second-plan', plan_sha256='9'*64, bundle_sha256='8'*64)
        second = succeed()
        self.assertNotEqual(first['operation_id'], second['operation_id'])
        self.assertEqual(first['binding']['jobs'], second['binding']['jobs'])
        self.assertEqual(first['binding_sha256'], self.f.open_binding['deployment_binding_sha256'])
        self.f.memory.calls.clear()
        result = self.f.execute('open')
        self.assertEqual(result['status'], 'REJECTED', result)
        self.assertEqual(result['reason'], 'DEPLOYMENT_NOT_CURRENT')
        with self.assertRaisesRegex(ValueError, 'DEPLOYMENT_NOT_CURRENT'):
            control.runner.deployment_binding(
                self.selected, self.f.memory.data, self.f.evidence('open'), 'token', self.f.github)
        self.assertEqual(self.f.memory.data['gate']['state'], 'CLOSED')
        self.assertFalse(self.f.memory.calls)

    def test_accounting_race_prevents_execution_and_preserves_reservation(self):
        self.execute('reserve')
        self.store.before_commit = lambda: self.f.memory.data['accounting'].update(unresolved_launches=1)
        result = self.execute('claim-execution')
        self.assertFalse(result['execution_allowed'])
        self.assertEqual(self.store.records['OPERATION#' + rc.operation_id(self.binding)]['state'], 'RESERVED')

    def test_changed_closure_between_reserve_and_claim_never_grants(self):
        self.execute('reserve')
        self.f.memory.data['gate']['closure']['id'] = 'f'*64
        self.assertFalse(self.execute('claim-execution')['execution_allowed'])
        self.assertNotIn('job_execution_claims', self.store.records['ENVIRONMENT'])

    def test_nonzero_obligations_reject_before_any_ownership_write(self):
        for key in ('unresolved_launches', 'occupied_slots'):
            self.f.memory.data['accounting'][key] = 1
            with self.assertRaises(ValueError): jobs.observe(self.specs, self.client)
            self.f.memory.data['accounting'][key] = 0
        self.assertFalse(self.store.actions)

    def test_matching_initialization_is_required(self):
        self.f.memory.data['accounting']['initialization_id'] = 'f'*64
        with self.assertRaises(ValueError): jobs.observe(self.specs, self.client)

    def test_missing_records_never_select_bootstrap(self):
        for key in ('gate', 'accounting'):
            saved = self.f.memory.data[key]; self.f.memory.data[key] = None
            with self.assertRaises(ValueError): jobs.observe(self.specs, self.client)
            self.f.memory.data[key] = saved

    def test_table_replacement_stales_the_reviewed_snapshot(self):
        self.f.tables['ledger']['table_id'] = 'replacement'
        self.assertFalse(self.execute('reserve')['execution_allowed'])
        self.assertFalse(self.store.actions)

    def test_established_missing_table_does_not_fall_back(self):
        self.client.describe_table.side_effect = ClientError({'Error': {'Code': 'ResourceNotFoundException'}}, 'DescribeTable')
        with self.assertRaises(rc.StoreReadError): self.reader(self.proofs)

    def test_table_outage_is_not_first_use(self):
        self.first_install()
        self.client.describe_table.side_effect = ClientError({'Error': {'Code': 'AccessDeniedException'}}, 'DescribeTable')
        with self.assertRaises(rc.StoreReadError): jobs.observe(self.specs, self.client, now=control.NOW)

    def test_live_reader_is_required_for_nonempty_job_requirements(self):
        self.assertFalse(self.execute('reserve', reader=False)['execution_allowed'])
        self.assertFalse(self.store.actions)

    def test_unknown_claim_acknowledgement_never_returns_permission_or_retries(self):
        self.execute('reserve'); self.store.lose_ack = True
        result = self.execute('claim-execution')
        self.assertEqual(result['status'], 'UNCERTAIN'); self.assertFalse(result['execution_allowed'])
        self.store.lose_ack = False
        self.assertFalse(self.execute('claim-execution')['execution_allowed'])
        self.assertEqual(len(self.store.actions), 2)

    def test_legacy_binding_is_readable_but_cannot_reserve(self):
        legacy = deepcopy(self.binding); legacy['schema_version'] = 1; legacy.pop('jobs')
        ctx = rc.TrustedContext(old.SCOPE, old.PARAMETER, frozenset())
        rc.Coordinator(None, ctx, lambda _: None)._binding(legacy)
        self.assertEqual(self.execute('reserve', binding=legacy)['reason'], 'JOB_REQUIREMENTS_REQUIRED')

    def test_legacy_reserved_operation_can_still_be_cancelled(self):
        self.execute('reserve')
        legacy = deepcopy(self.binding); legacy['schema_version'] = 1; legacy.pop('jobs')
        operation = self.store.records['OPERATION#' + rc.operation_id(legacy)]
        operation.update(binding=legacy, binding_sha256=rc.digest(legacy))
        ctx = rc.TrustedContext(old.SCOPE, old.PARAMETER, frozenset({'cancel-before-execution'}), legacy)
        result = rc.Coordinator(self.store, ctx, lambda _: old.SSM).execute('cancel-before-execution', binding=legacy)
        self.assertEqual(result['status'], 'COMMITTED')
        self.assertIsNone(self.store.records['ENVIRONMENT']['active_operation_id'])

    def test_foundation_requires_every_registered_app_in_one_transaction(self):
        app = deepcopy(self.f.target); app.pop('broker_artifact'); app['application_id'] = 'billing'
        app['artifacts']['key_prefix'] = 'plans/billing/'
        apps = jobs.entries(self.f.apps); apps['billing-dev'] = app
        controls = jobs.entries(self.f.registry); controls['billing-dev'] = deepcopy(control.POLICY)
        self.policies['targets']['billing-dev'] = {'mode': 'DRAINED'}
        self.specs = self.select(foundation_scope=True, applications=rc.canonical({'schema_version':1,'targets':apps}),
                                controllers=rc.canonical({'schema_version':1,'targets':controls}))
        spec = self.specs[0]
        tables = {k: {'table_arn': v['table_arn'], 'table_id': 'billing-'+k} for k,v in spec['tables'].items()}
        other_gate = deepcopy(self.f.memory.data['gate'])
        other_gate.update(scope=spec['scope'], pk=gate.keys(spec['scope'])['gate'], tables=tables,
                          execution_ledger_arn=tables['ledger']['table_arn'])
        other_accounting = deepcopy(self.f.memory.data['accounting'])
        other_accounting.update(scope=spec['scope'], pk=gate.keys(spec['scope'])['accounting'])
        self.f.memory.data.update(billing_gate=other_gate, billing_accounting=other_accounting)
        original = self.f.describe
        def describe(**request):
            for k,t in tables.items():
                if request['TableName'] == t['table_arn']:
                    return {'Table':{'TableArn':t['table_arn'],'TableId':t['table_id'],'TableStatus':'ACTIVE',
                                     'SSEDescription':{'KMSMasterKeyArn':spec['tables'][k]['cmk_arn']}}}
            return original(**request)
        self.client.describe_table.side_effect = describe
        self.proofs = jobs.observe(self.specs, self.client)[0]
        self.binding = old.binding('foundation'); self.binding['jobs'] = self.proofs
        self.reader = jobs.condition_reader(self.specs, self.client, old.SCOPE)
        self.assertEqual(self.execute('reserve')['status'], 'COMMITTED')
        self.assertEqual(len(self.store.actions[0]), 4)
        self.f.memory.data['billing_accounting']['occupied_slots'] = 1
        self.assertFalse(self.execute('claim-execution')['execution_allowed'])
        self.assertEqual(len(self.store.actions), 1)

    def test_planning_status_and_manifest_retain_the_reviewed_jobs(self):
        selected = deepcopy(self.selected); selected['job_targets'] = self.specs
        observed = plan.observe_status(selected, rc.MemoryStore([old.environment()]), self.client)
        self.assertEqual(observed['jobs'], self.proofs)
        source = control.art.mf.SOURCE
        target = deepcopy(self.f.target); target.pop('broker_artifact')
        resolved = deepcopy(selected['resolved']); resolved.update(configuration=target, sha256=rc.digest(target))
        prepared = rm.prepare_plan(resolved, source=source, execution=control.art.mf.EXECUTION,
            coordinator_status=observed, application_inputs=rc.canonical({'jobs':{},'admission_generation':gate.next_generation(self.f.memory.data['gate'])}),
            lockfile=control.art.mf.LOCKFILE, terraform_version=target['terraform_version'])
        self.assertEqual(prepared['jobs'], self.proofs)
        self.assertEqual(prepared['context']['jobs_sha256'], rc.digest(self.proofs))
        from_fixture = control.art.mf
        bundle = from_fixture.package(from_fixture.files_for(prepared))
        manifest = rm.build_manifest(prepared, bundle, {'bucket':target['artifacts']['bucket'],'key':'plans/reports/test/plan.zip','version_id':'v1'})
        self.assertEqual(rm.json_bytes(manifest)['jobs'], self.proofs)

    def test_missing_registry_entry_fails_closed(self):
        for name in ('policies', 'controllers'):
            with self.assertRaises(KeyError): self.select(**{name: {'schema_version': 1, 'targets': {}} if name == 'policies' else b'{"schema_version":1,"targets":{}}'})

    def test_foreign_application_cannot_enter_foundation_scope(self):
        app = deepcopy(self.f.target); app['account_id'] = '999999999999'
        with self.assertRaises(ValueError): self.select(foundation_scope=True, applications=rc.canonical({'schema_version':1,'targets':{'reports-dev':app}}))

    def test_reviewed_inventory_cannot_drop_or_substitute_an_application(self):
        for proofs in ([], [dict(self.proofs[0], policy_sha256='f'*64)]):
            with self.assertRaises(ValueError): self.reader(proofs)

    def test_application_first_install_has_absent_ledger_and_conditional_gate_absence(self):
        proofs, checks = self.first_install()
        self.assertIsNone(proofs[0]['tables']['ledger']['table_id'])
        self.assertEqual(len(checks), 1)
        self.assertEqual(checks[0]['ConditionCheck']['ConditionExpression'], 'attribute_not_exists(#pk)')
        self.client.scan.assert_called_with(TableName=self.f.tables['gate']['table_arn'], ConsistentRead=True, Limit=1,
                                            ProjectionExpression='pk', Select='SPECIFIC_ATTRIBUTES')

    def test_foundation_first_install_can_precede_both_tables(self):
        proofs, checks = self.first_install(foundation_scope=True, absent_gate=True)
        self.assertTrue(all(t['table_id'] is None for t in proofs[0]['tables'].values()))
        self.assertEqual(checks, [])  # Explicitly depends on independently fenced writers.

    def test_application_first_install_requires_foundation_gate(self):
        with self.assertRaises(ValueError): self.first_install(absent_gate=True)

    def test_first_install_rejects_an_existing_empty_ledger(self):
        self.first_install(); self.client.describe_table.side_effect = self.f.describe
        with self.assertRaisesRegex(ValueError, 'LEDGER_EXISTS'): jobs.observe(self.specs, self.client, now=control.NOW)

    def test_first_install_evidence_expiry_rejects_at_claim_time(self):
        self.first_install()
        with self.assertRaisesRegex(ValueError, 'EXPIRED'): jobs.observe(self.specs, self.client, now=control.NOW + timedelta(hours=2))

    def test_first_install_nonempty_incomplete_and_restored_history_reject(self):
        self.first_install()
        for scan in ({'Items': [{'pk': {'S': 'orphan'}}]}, {'Items': [], 'LastEvaluatedKey': {'pk': {'S': 'more'}}}):
            self.client.scan.return_value = scan
            with self.assertRaises(ValueError): jobs.observe(self.specs, self.client, now=control.NOW)
        self.client.scan.return_value = {'Items': []}
        original = self.client.describe_table.side_effect
        def restored(**request):
            value = original(**request); value['Table']['RestoreSummary'] = {'RestoreInProgress': False}; return value
        self.client.describe_table.side_effect = restored
        with self.assertRaises(ValueError): jobs.observe(self.specs, self.client, now=control.NOW)

    def test_first_install_cannot_use_a_promoted_package(self):
        self.policies['targets']['reports-dev'] = {'mode':'FIRST_INSTALL','evidence':{'first_use':True,'history_intact':True,'writers_fenced':True,
            'provenance':'history','valid_until':(control.NOW+timedelta(hours=1)).isoformat(),'references':[old.REFERENCE]}}
        with self.assertRaisesRegex(ValueError, 'BOOTSTRAP_PACKAGE'): self.select()

    def test_generation_is_bound_to_scope_initialization_and_closure(self):
        original = gate.next_generation(self.f.memory.data['gate'])
        for field in ('initialization_id', 'closure'):
            changed = deepcopy(self.f.memory.data['gate'])
            if field == 'closure': changed[field]['id'] = 'f'*64
            else: changed[field] = 'f'*64
            self.assertNotEqual(original, gate.next_generation(changed))
        changed = deepcopy(self.f.memory.data['gate']); changed['scope']['application_id'] = 'another'
        self.assertNotEqual(original, gate.next_generation(changed))
        self.assertEqual(self.f.execute('status')['next_admission_generation'], original)

    def test_repeated_close_preserves_next_generation(self):
        before = gate.next_generation(self.f.memory.data['gate'])
        self.assertEqual(self.f.execute('close')['status'], 'OBSERVED')
        self.assertEqual(before, gate.next_generation(self.f.memory.data['gate']))

    def test_close_then_reopen_cannot_reuse_previous_generation_or_deployment(self):
        self.assertEqual(self.f.execute('open')['status'], 'COMMITTED')
        old_generation = self.f.memory.data['gate']['admission_generation']
        self.f.execute('close'); self.f.execute('mark-fenced'); self.f.execute('mark-drained')
        self.assertNotEqual(old_generation, gate.next_generation(self.f.memory.data['gate']))
        self.assertEqual(self.f.execute('open')['reason'], 'DEPLOYMENT_CLOSURE_CHANGED')

    def test_open_rejects_bootstrap_or_legacy_deployment(self):
        operation = self.f.memory.data['operation']
        saved = deepcopy(operation)
        operation['binding']['schema_version'] = 1; operation['binding'].pop('jobs')
        operation['binding_sha256'] = rc.digest(operation['binding']); operation['evidence']['binding_sha256'] = operation['binding_sha256']
        self.assertEqual(self.f.execute('open')['reason'], 'DEPLOYMENT_JOB_PROOF_REQUIRED')
        self.f.memory.data['operation'] = saved
        proof = saved['binding']['jobs'][0]
        proof.update(mode='FIRST_INSTALL', initialization_id=None, closure_id=None, gate_revision=None, gate_sha256=None,
                     evidence={'first_use': True, 'history_intact': True, 'writers_fenced': True, 'provenance': 'reviewed',
                               'valid_until': (control.NOW+timedelta(hours=1)).isoformat(), 'references': [old.REFERENCE]})
        proof['tables']['ledger']['table_id'] = None
        saved['binding_sha256'] = rc.digest(saved['binding']); saved['evidence']['binding_sha256'] = saved['binding_sha256']
        self.assertEqual(self.f.execute('open')['reason'], 'DEPLOYMENT_CLOSURE_CHANGED')

    def test_package_publication_requires_drained_source_and_its_generation(self):
        selected, value = control.art.inputs()
        for mutate in (lambda v: v['catalog'].update(admission_generation='old'),
                       lambda v: v['source_release']['binding'].update(schema_version=1)):
            changed = deepcopy(value); mutate(changed)
            if changed['source_release']['binding']['schema_version'] == 1:
                changed['source_release']['binding'].pop('jobs')
            changed['source_release']['binding_sha256'] = rc.digest(changed['source_release']['binding'])
            with self.assertRaisesRegex(ValueError, 'CLOSURE'):
                control.art.ba.recipe(selected, rc.canonical(changed))

    def test_complete_publication_example_matches_current_contract(self):
        selected, _ = control.art.inputs()
        control.art.ba.recipe(selected, (ROOT/'.github/broker-artifacts/release.example.json').read_bytes())

    def test_input_generation_must_match_closure(self):
        generation = gate.next_generation(self.f.memory.data['gate'])
        jobs.check_application_inputs(self.f.target, self.proofs, {'admission_generation': generation})
        with self.assertRaisesRegex(ValueError, 'GENERATION'): jobs.check_application_inputs(self.f.target, self.proofs, {'admission_generation':'old'})

    def test_plan_inventory_detects_removed_and_replaced_foundation_gate(self):
        proof = self.proofs[0]; name = proof['tables']['gate']['table_arn'].rsplit('/',1)[1]
        resource = {'address':'module.baseline.module.job_admission_gate["reports"].aws_dynamodb_table.admission_gate',
                    'type':'aws_dynamodb_table','values':{'name':name}}
        document = {'planned_values':{'root_module':{'resources':[resource]}}, 'prior_state':{'values':{'root_module':{'resources':[resource]}}}}
        jobs.plan_inventory(document, {'jobs':self.proofs}, foundation=True)
        with self.assertRaises(ValueError): jobs.plan_inventory(document, {'jobs':[]}, foundation=True)
        document['resource_changes'] = [{'type':'aws_dynamodb_table','change':{'before':{'name':name},'after':{'name':name},'actions':['delete','create']}}]
        with self.assertRaises(ValueError): jobs.plan_inventory(document, {'jobs':self.proofs}, foundation=True)

    def test_first_install_plan_requires_new_ledger_and_disabled_delivery(self):
        proofs, _ = self.first_install(); name = proofs[0]['tables']['ledger']['table_arn'].rsplit('/',1)[1]
        resource = {'address':'module.jobs.aws_dynamodb_table.execution_ledger','type':'aws_dynamodb_table','values':{'name':name}}
        document = {'planned_values':{'root_module':{'resources':[resource]}},'resource_changes':[{
            'type':'aws_dynamodb_table','change':{'before':None,'after':{'name':name},'actions':['create']}}]}
        jobs.plan_inventory(document, {'jobs':proofs}, foundation=False)
        document['planned_values']['root_module']['resources'].append({'type':'aws_lambda_function','address':'broker','values':{'reserved_concurrent_executions':0}})
        with self.assertRaisesRegex(ValueError,'BOOTSTRAP_PACKAGE'): jobs.plan_inventory(document, {'jobs':proofs}, foundation=False)
        document['planned_values']['root_module']['resources'].pop()
        document['prior_state']={'values':{'root_module':{'resources':[resource]}}}
        with self.assertRaisesRegex(ValueError,'PRIOR_HISTORY'): jobs.plan_inventory(document, {'jobs':proofs}, foundation=False)

    def test_sdk_transact_write_includes_conditions_and_owner_writes_together(self):
        client = boto3.client('dynamodb', region_name='us-east-1', aws_access_key_id='synthetic', aws_secret_access_key='synthetic',
                             config=Config(**rc.dynamodb_client_config()))
        _, checks = jobs.observe(self.specs, self.client)
        captured = []
        client.meta.events.register('before-parameter-build.dynamodb.TransactWriteItems', lambda params, **kwargs: captured.append(deepcopy(params)))
        with Stubber(client) as stub:
            stub.add_response('transact_write_items', old.ACK, {'TransactItems':ANY, 'ClientRequestToken':ANY})
            rc.DynamoStore(client, old.SCOPE['table_arn']).commit([old.environment(), None],
                [dict(old.environment(), active_operation_id='a'*64), {'pk':'OPERATION#synthetic'}], checks)
        actions = captured[0]['TransactItems']
        self.assertEqual(len(actions), 4); self.assertEqual(actions[2:], checks)
        self.assertTrue(all('Put' in a for a in actions[:2]))
        accounting = actions[-1]['ConditionCheck']
        self.assertIn('#pending = :zero AND #occupied = :zero', accounting['ConditionExpression'])

    def test_ordinary_coordinator_sessions_exclude_catalog_access_and_fit_sts(self):
        deny = {'Effect': 'Deny', 'Resource': '*', 'Action': ['dynamodb:GetItem', 'dynamodb:ConditionCheckItem'],
                'Condition': {'ForAnyValue:StringEquals': {'dynamodb:LeadingKeys': ['catalog:v1:current']}}}
        for name, policy in (
            ('application', plan.status_policy(dict(self.selected, job_targets=self.specs))),
            ('foundation', jobs.status_policy(self.selected)),
            ('lifecycle', jobs.status_policy(self.selected, lifecycle=True)),
            ('coordinator', jobs.coordinator_policy()),
        ):
            with self.subTest(session=name):
                self.assertLessEqual(len(rc.canonical(policy)), 2048)
                self.assertIn(deny, policy['Statement'])
                self.assertIn({'Effect': 'Allow', 'Action': '*', 'Resource': '*'}, policy['Statement'])
                limits = [s['NotAction'] for s in policy['Statement'] if 'NotAction' in s]
                if name == 'coordinator':
                    self.assertEqual(limits, [])
                else:
                    reads = {'dynamodb:GetItem', 'dynamodb:DescribeTable', 'dynamodb:Scan',
                             'kms:Decrypt', 'kms:DescribeKey', 'ssm:GetParameter'}
                    if name == 'lifecycle':
                        reads.add('s3:GetObjectVersion')
                    self.assertEqual([set(actions) for actions in limits], [reads])

    def test_all_ordinary_coordinator_workflow_steps_apply_session_limits(self):
        for workflow, read, writes in (('application-release', 'status_policy', 2),
                                       ('foundation-release', 'status_policy', 2),
                                       ('lifecycle', 'read_policy', 1)):
            text = (ROOT / '.github/workflows' / (workflow + '.yml')).read_text()
            steps = [step for step in text.split('      - name: ') if 'role-to-assume:' in step
                     and '.coordination.coordinator_role_arn' in step]
            with self.subTest(workflow=workflow):
                self.assertEqual(len(steps), writes + 1)
                self.assertIn('inline-session-policy: ${{ steps.select.outputs.' + read + ' }}', steps[0])
                for step in steps[1:]:
                    self.assertIn('inline-session-policy: ${{ steps.select.outputs.coordinator_policy }}', step)

    def test_workflow_carries_foundation_snapshot_and_keeps_aws_disabled(self):
        text = (ROOT/'.github/workflows/foundation-release.yml').read_text()
        self.assertIn('  job-status:', text)
        self.assertEqual(text.count('RELEASE_JOBS: ${{ needs.job-status.outputs.jobs }}'), 5)
        self.assertIn('inline-session-policy: ${{ steps.select.outputs.status_policy }}', text)
        self.assertEqual(jobs.entries((ROOT/'.github/job-release/targets.json').read_bytes()), {})
        policy = jobs.status_policy(self.selected)
        self.assertIn('dynamodb:Scan', policy['Statement'][1]['NotAction'])
        self.assertNotIn('dynamodb:PutItem', policy['Statement'][1]['NotAction'])


if __name__ == '__main__':
    unittest.main()

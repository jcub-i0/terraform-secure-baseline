#!/usr/bin/env python3
"""Offline lifecycle acceptance and SDK transaction regressions; no AWS calls."""
from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
import importlib.util
from pathlib import Path
import sys
from threading import Barrier
import unittest

import boto3
from botocore.config import Config
from botocore.stub import ANY, Stubber

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts/deployment'))
import release_coordinator as rc
import lifecycle_records as lr
import release_operator as operator

spec = importlib.util.spec_from_file_location('release_fixture', Path(__file__).with_name('test-release-coordinator.py'))
legacy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(legacy)
SCOPE, PARAMETER = legacy.SCOPE, legacy.PARAMETER
NOW = '2026-12-09T12:00:00+00:00'
TABLE_ID = 'coordination-incarnation-1'
STORAGE = {'bucket': 'unit-artifacts', 'prefix': 'lifecycle-evidence/'}


def ref(name='decision'):
    return {'uri': f's3://unit-artifacts/lifecycle-evidence/{name}.json?versionId=v1', 'sha256': 'a' * 64}


def target(name, *, application=None):
    value = {'target_id': name,
             'backend': {'bucket': 'unit-state', 'key': name + '.tfstate', 'region': 'us-east-1', 'workspace': 'default'},
             'executor': {'repository': 'example/platform', 'workflow_ref': 'example/platform/.github/workflows/retirement.yml@refs/heads/main',
                          'job': 'retire', 'role_arn': 'arn:aws:iam::123456789012:role/foundation-retirement/' + name},
             'artifact_prefix': 'retirement-plans/' + name + '/'}
    if application:
        prefix = 'arn:aws:dynamodb:us-east-1:123456789012:table/' + name
        value.update(application_id=application, tables={'gate': prefix + '-gate', 'ledger': prefix + '-ledger'})
    return value


def intent():
    return {'schema_version': 1, 'scope': deepcopy(SCOPE), 'table_id': TABLE_ID,
            'configuration_revision': 'b' * 40, 'request': {'repository': 'example/platform', 'run_id': '10', 'run_attempt': 1},
            'approval': ref(), 'storage': deepcopy(STORAGE), 'foundation': target('foundation'),
            'applications': {'reports': target('reports', application='reports')}}


def live_job(app):
    return {'scope': {k: SCOPE[k] for k in ('environment', 'account_id', 'region')} | {'application_id': app['application_id']},
            'target_id': app['target_id'], 'policy_sha256': 'c' * 64, 'mode': 'DRAINED',
            'tables': {k: {'table_arn': arn, 'table_id': k + '-incarnation-1'} for k, arn in app['tables'].items()},
            'initialization_id': 'd' * 64, 'closure_id': 'e' * 64, 'gate_revision': 7, 'gate_sha256': 'f' * 64, 'evidence': None}


class CheckedMemory(rc.MemoryStore):
    """Simulates atomic prerequisite failure, not AWS expression evaluation."""
    reject_checks = False

    def commit(self, before, after, checks=()):
        if checks and self.reject_checks:
            raise rc.StoreRejected('CONDITION_FAILED')
        return super().commit(before, after)


class LifecycleTests(unittest.TestCase):
    def setUp(self):
        self.store = CheckedMemory([legacy.environment()])
        self.intent = intent()
        self.identity = {'table_arn': SCOPE['table_arn'], 'table_id': TABLE_ID, 'restored': False}
        self.jobs_available = True
        self.job_reads = 0
        self.serial = 100

    @property
    def life(self):
        return self.store.records['LIFECYCLE#' + lr.lifecycle_id(self.intent)]

    @property
    def env(self):
        return self.store.records['ENVIRONMENT']

    def reader(self, expected):
        self.job_reads += 1
        if not self.jobs_available:
            raise rc.StoreReadError('JOB_TABLE_UNAVAILABLE')
        return [{'ConditionCheck': {'TableName': table['table_arn'], 'Key': {'pk': {'S': 'synthetic'}},
                                   'ConditionExpression': 'attribute_exists(pk)'}}
                for job in expected for table in job['tables'].values()]

    def controller(self, binding=None, evidence=None, snapshot=None, *, ordinary=False, store=None, commands=None):
        context = rc.TrustedContext(deepcopy(SCOPE), PARAMETER, frozenset(commands or rc.COMMANDS),
                    deepcopy(binding), deepcopy(evidence), snapshot, None if ordinary else deepcopy(self.intent))
        return rc.Coordinator(store or self.store, context, lambda _: deepcopy(legacy.SSM), clock=lambda: NOW,
                              job_reader=self.reader, table_identity_reader=lambda: deepcopy(self.identity))

    def run_command(self, command, binding=None, evidence=None, **kwargs):
        c = self.controller(binding, evidence)
        if command in lr.CONTROL_COMMANDS | {'resolve'}:
            snapshot = lr.LifecycleCoordinator(c).snapshot(rc.operation_id(binding) if binding else None, intent=self.intent)
            c = self.controller(binding, evidence, rc.digest(snapshot))
        return c.execute(command, binding=binding, evidence=evidence, **kwargs)

    def begin(self):
        result = self.run_command('begin-lifecycle')
        self.assertEqual(result['status'], 'COMMITTED', result)
        return result

    def step(self, target_id='reports', action='destroy', mode='LIVE', predecessor=None):
        self.serial += 1
        app = target_id in self.intent['applications']
        target = self.intent['applications'][target_id] if app else self.intent['foundation']
        requirements = {target_id: {'mode': mode, 'source_operation_id': predecessor if mode == 'CONTINUATION' else None}} if app else {
            k: {'mode': 'RETIRED' if v['retirement'] else 'LIVE',
                'source_operation_id': v['retirement']['operation_id'] if v['retirement'] else None}
            for k, v in self.life['application_results'].items()}
        jobs = [live_job(self.intent['applications'][k]) for k, v in requirements.items() if v['mode'] == 'LIVE']
        return {'schema_version': 3, 'scope': deepcopy(SCOPE), 'kind': 'application' if app else 'foundation',
                'mode': 'apply' if action == 'prepare' else 'destroy', 'target_id': target_id, 'backend': deepcopy(target['backend']),
                'executor': {k: target['executor'][k] for k in ('repository', 'workflow_ref', 'job')} |
                            {'workflow_sha': 'a' * 40, 'run_id': str(self.serial), 'run_attempt': 1},
                'source_revision': 'b' * 40, 'approval': ref('step-approval'), 'foundation': None, 'jobs': jobs,
                'artifact': {'bucket': STORAGE['bucket'], 'key': target['artifact_prefix'] + str(self.serial), 'version_id': 'v2',
                             'plan_sha256': 'c' * 64, 'bundle_sha256': 'd' * 64},
                'lifecycle': {'id': lr.lifecycle_id(self.intent), 'binding_sha256': rc.digest(self.intent), 'action': action,
                              'role_arn': target['executor']['role_arn'], 'predecessor': predecessor,
                              'preconditions': {'reference': ref('quiescence'), 'valid_until': '2026-12-10T00:00:00Z',
                                  'writers_fenced': True, 'effective_quiescence_established': True, 'applications': requirements}}}

    def claim(self, binding):
        result = self.run_command('reserve', binding)
        self.assertEqual(result['status'], 'COMMITTED', result)
        result = self.run_command('claim-execution', binding)
        self.assertEqual(result['status'], 'EXECUTION_GRANTED', result)
        return result

    def evidence(self, binding, claim, *, failed=False, recovery=None):
        disposition = 'PREPARED' if binding['mode'] == 'apply' else 'RETIRED'
        if binding['kind'] == 'application' and binding['lifecycle']['preconditions']['applications'][binding['target_id']]['mode'] == 'ABSENT':
            disposition = 'VERIFIED_ABSENT'
        common = {'reference': ref('outcome'), 'operation_id': claim['operation_id'], 'binding_sha256': claim['binding_sha256'],
                  'execution_claim_id': claim['execution_claim_id'],
                  'retirement_disposition': None if failed or recovery == 'RETRY_REQUIRED' else disposition}
        if recovery:
            return common | {'kind': 'recovery', 'executor_fenced': True, 'effects_reconciled': True,
                             'fence_maintained': True, 'disposition': recovery}
        return common | {'kind': 'execution', 'executor': deepcopy(binding['executor']), 'execution_status': 'COMPLETED',
                         'terraform_exit_code': 1 if failed else 0, 'acceptance': 'FAILED' if failed else 'PASSED'}

    def finish_step(self, binding, *, failed=False):
        claim = self.claim(binding)
        result = self.run_command('record-outcome', binding, self.evidence(binding, claim, failed=failed),
                                  execution_claim_id=claim['execution_claim_id'])
        self.assertEqual(result['status'], 'COMMITTED', result)
        return claim

    def closeout(self, command):
        return {'kind': command, 'lifecycle_id': lr.lifecycle_id(self.intent), 'binding_sha256': rc.digest(self.intent),
                'reference': ref('closeout'), 'acceptance': 'PASSED'}

    def test_begin_blocks_without_claim_and_only_explicitly_upgrades_environment(self):
        before = deepcopy(self.store.records)
        self.controller(ordinary=True).execute('status')
        self.assertEqual(before, self.store.records)
        result = self.begin()
        self.assertFalse(result['execution_allowed'])
        self.assertEqual((self.env['schema_version'], self.env['eligibility']), (2, 'BLOCKED'))
        self.assertIsNone(self.env['publication'])
        self.assertFalse(self.life['execution_started'])
        self.assertEqual(self.env['active_lifecycle_id'], lr.lifecycle_id(self.intent))

    def test_whole_retirement_retains_ownership_after_ledger_deletion(self):
        self.begin()
        self.finish_step(self.step(action='prepare'))
        self.assertEqual(self.env['eligibility'], 'BLOCKED')
        self.assertIsNone(self.life['application_results']['reports']['retirement'])
        self.finish_step(self.step())
        self.jobs_available = False
        count = self.job_reads
        self.assertIsNone(self.env['active_operation_id'])
        self.assertIsNotNone(self.env['active_lifecycle_id'])
        self.finish_step(self.step('foundation'))
        self.assertEqual(self.job_reads, count)
        result = self.run_command('complete-lifecycle', evidence=self.closeout('complete-lifecycle'))
        self.assertEqual(result['lifecycle_state'], 'COMPLETED', result)
        self.assertIsNone(self.env['active_lifecycle_id'])
        self.assertEqual(self.env['eligibility'], 'BLOCKED')
        self.assertTrue(self.life['foundation_result']['retirement'])
        self.assertEqual(len([k for k in self.store.records if k.startswith('OPERATION#')]), 3)

    def test_ordinary_application_foundation_and_operator_paths_cannot_unlock(self):
        self.begin()
        for kind in ('application', 'foundation'):
            b = legacy.binding(kind)
            self.assertFalse(self.controller(b, ordinary=True).execute('reserve', binding=b)['execution_allowed'])
            self.assertIsNone(self.env['active_operation_id'])
        selected = {'resolved': {'configuration': {'coordination': {'table_arn': SCOPE['table_arn']}}}}
        # Patch only selection extraction; the real snapshot guard must reject.
        from unittest.mock import patch
        with patch.object(operator, 'context', return_value=rc.TrustedContext(SCOPE, PARAMETER, frozenset({'status'}))):
            with self.assertRaisesRegex(ValueError, 'LIFECYCLE_REQUIRES_PROTECTED_ADAPTER'):
                operator.snapshot(selected, self.store)

    def test_foundation_prepare_does_not_publish_or_reopen_eligibility(self):
        self.begin()
        self.finish_step(self.step('foundation', action='prepare'))
        self.assertEqual(self.env['eligibility'], 'BLOCKED')
        self.assertIsNone(self.env['publication'])
        self.assertIsNone(self.life['foundation_result']['retirement'])

    def test_foundation_destroy_requires_every_application(self):
        self.intent['applications']['billing'] = target('billing', application='billing')
        self.begin()
        self.finish_step(self.step())
        self.assertEqual(self.run_command('reserve', self.step('foundation'))['status'], 'REJECTED')
        self.finish_step(self.step('billing'))
        self.assertEqual(self.run_command('reserve', self.step('foundation'))['status'], 'COMMITTED')

    def test_partial_teardown_requires_reviewed_fresh_continuation(self):
        self.begin()
        b = self.step();claim = self.finish_step(b, failed=True)
        self.jobs_available = False
        self.assertEqual(self.life['state'], 'RECOVERY_REQUIRED')
        self.assertEqual(self.run_command('reserve', self.step(mode='CONTINUATION', predecessor=claim['operation_id']))['status'], 'REJECTED')
        recovery = self.evidence(b, claim, recovery='RETRY_REQUIRED')
        result = self.run_command('resolve', b, recovery)
        self.assertEqual(result['status'], 'COMMITTED', result)
        self.assertIsNone(self.life['application_results']['reports']['retirement'])
        self.assertEqual(self.run_command('reserve', self.step())['status'], 'REJECTED')
        retry = self.step(mode='CONTINUATION', predecessor=claim['operation_id'])
        self.finish_step(retry)
        self.finish_step(self.step('foundation'))

    def test_verified_recovery_completion_creates_receipt_without_reexecution(self):
        self.begin();b = self.step();claim = self.claim(b)
        result = self.run_command('resolve', b, self.evidence(b, claim, recovery='VERIFIED_COMPLETED'))
        self.assertEqual(result['status'], 'COMMITTED', result)
        self.assertTrue(self.life['application_results']['reports']['retirement'])
        self.assertFalse(self.run_command('claim-execution', b)['execution_allowed'])

    def test_recovery_cannot_use_same_dispatch_or_another_target(self):
        self.begin();b = self.step();claim = self.finish_step(b, failed=True)
        self.run_command('resolve', b, self.evidence(b, claim, recovery='RETRY_REQUIRED'))
        retry = self.step(mode='CONTINUATION', predecessor=claim['operation_id'])
        retry['executor']['run_id'] = b['executor']['run_id']
        self.assertEqual(self.run_command('reserve', retry)['status'], 'REJECTED')
        retry = self.step('foundation', predecessor=claim['operation_id'])
        self.assertEqual(self.run_command('reserve', retry)['status'], 'REJECTED')

    def test_missing_ledger_or_installation_receipt_cannot_prove_drain(self):
        self.begin();self.jobs_available = False
        self.assertNotEqual(self.run_command('reserve', self.step())['status'], 'COMMITTED')
        self.jobs_available = True
        b = self.step();b['lifecycle']['preconditions']['effective_quiescence_established'] = False
        self.assertEqual(self.run_command('reserve', b)['status'], 'REJECTED')

    def test_expiry_and_changed_atomic_job_conditions_block_claim(self):
        self.begin();b = self.step()
        self.assertEqual(self.run_command('reserve', b)['status'], 'COMMITTED')
        self.store.reject_checks = True
        self.assertEqual(self.run_command('claim-execution', b)['status'], 'REJECTED')
        self.assertFalse(self.life['execution_started'])
        self.store.reject_checks = False
        self.run_command('cancel-before-execution', b)
        b = self.step();b['lifecycle']['preconditions']['valid_until'] = '2026-12-08T00:00:00Z'
        self.assertEqual(self.run_command('reserve', b)['status'], 'REJECTED')

    def test_cancel_step_keeps_lifecycle_and_cancel_lifecycle_stays_blocked(self):
        self.begin();b = self.step();self.run_command('reserve', b)
        self.assertEqual(self.run_command('cancel-before-execution', b)['status'], 'COMMITTED')
        self.assertIsNotNone(self.env['active_lifecycle_id'])
        result = self.run_command('cancel-lifecycle', evidence=self.closeout('cancel-lifecycle'))
        self.assertEqual(result['status'], 'COMMITTED', result)
        self.assertEqual((self.life['state'], self.env['eligibility']), ('CANCELLED', 'BLOCKED'))

    def test_any_previous_claim_prevents_lifecycle_cancellation(self):
        self.begin();self.finish_step(self.step(action='prepare'))
        result = self.run_command('cancel-lifecycle', evidence=self.closeout('cancel-lifecycle'))
        self.assertEqual(result['status'], 'REJECTED')
        self.assertIsNotNone(self.env['active_lifecycle_id'])

    def test_verified_absence_needs_explicit_accepted_noop_result(self):
        self.begin();b = self.step(mode='ABSENT');claim = self.claim(b)
        wrong = self.evidence(b, claim);wrong['retirement_disposition'] = 'RETIRED'
        self.assertEqual(self.run_command('record-outcome', b, wrong, execution_claim_id=claim['execution_claim_id'])['status'], 'REJECTED')
        right = self.evidence(b, claim)
        self.assertEqual(self.run_command('record-outcome', b, right, execution_claim_id=claim['execution_claim_id'])['status'], 'COMMITTED')
        self.assertEqual(self.life['application_results']['reports']['retirement']['disposition'], 'VERIFIED_ABSENT')

    def test_absence_cannot_replace_prior_execution_history(self):
        self.begin();self.finish_step(self.step(action='prepare'))
        self.assertEqual(self.run_command('reserve', self.step(mode='ABSENT'))['status'], 'REJECTED')

    def test_duplicate_claim_outcome_and_late_outcome_never_regrant(self):
        self.begin();b = self.step();claim = self.finish_step(b)
        self.assertFalse(self.run_command('claim-execution', b)['execution_allowed'])
        f = self.step('foundation');self.run_command('reserve', f)
        owner = self.env['active_operation_id']
        result = self.run_command('record-outcome', b, self.evidence(b, claim), execution_claim_id=claim['execution_claim_id'])
        self.assertEqual(result['status'], 'ALREADY_RECORDED', result)
        self.assertEqual(self.env['active_operation_id'], owner)
        changed = self.evidence(b, claim);changed['reference'] = ref('different')
        self.assertEqual(self.run_command('record-outcome', b, changed, execution_claim_id=claim['execution_claim_id'])['status'], 'REJECTED')

    def test_changed_plan_and_inventory_cannot_create_new_identity(self):
        self.begin();b = self.step();self.run_command('reserve', b)
        changed = deepcopy(b);changed['artifact']['plan_sha256'] = 'e' * 64
        self.assertEqual(rc.operation_id(b), rc.operation_id(changed))
        self.assertEqual(self.run_command('reserve', changed)['status'], 'REJECTED')
        self.intent['applications'] = {}
        self.assertEqual(self.controller().execute('status')['status'], 'OBSERVED')
        self.assertEqual(self.controller().execute('begin-lifecycle')['status'], 'REJECTED')

    def test_status_and_duplicate_begin_are_read_only(self):
        self.begin();before = deepcopy(self.store.records)
        result = self.controller(ordinary=True).execute('status')
        self.assertEqual(result['status'], 'OBSERVED', result)
        self.assertFalse(result['execution_allowed'])
        self.assertEqual(self.run_command('begin-lifecycle')['status'], 'ALREADY_RECORDED')
        self.assertEqual(before, self.store.records)

    def test_replaced_restored_or_missing_table_history_blocks_mutation(self):
        self.begin()
        for change in ({'table_id': 'replacement'}, {'restored': True}):
            original = deepcopy(self.identity);self.identity.update(change)
            self.assertEqual(self.controller().execute('reserve', binding=self.step())['status'], 'REJECTED')
            self.identity = original
        del self.store.records['LIFECYCLE#' + lr.lifecycle_id(self.intent)]
        self.assertEqual(self.controller(ordinary=True).execute('status')['status'], 'REJECTED')
        self.assertIsNotNone(self.env['active_lifecycle_id'])

    def test_unversioned_evidence_or_failed_acceptance_cannot_complete(self):
        self.begin();self.finish_step(self.step());self.finish_step(self.step('foundation'))
        for mutate in (lambda e: e.update(acceptance='UNKNOWN'),
                       lambda e: e['reference'].update(uri='s3://unit-artifacts/lifecycle-evidence/closeout.json')):
            e = self.closeout('complete-lifecycle');mutate(e)
            self.assertEqual(self.run_command('complete-lifecycle', evidence=e)['status'], 'REJECTED')
        self.assertIsNotNone(self.env['active_lifecycle_id'])

    def test_outcome_must_bind_exact_claim_and_plan(self):
        self.begin();b = self.step();claim = self.claim(b)
        for key, val in (('execution_claim_id', str(__import__('uuid').uuid4())), ('binding_sha256', '0' * 64)):
            e = self.evidence(b, claim);e[key] = val
            self.assertEqual(self.run_command('record-outcome', b, e, execution_claim_id=claim['execution_claim_id'])['status'], 'REJECTED')
        self.assertIsNotNone(self.env['active_operation_id'])

    def test_lifecycle_and_ordinary_reservation_race_has_one_owner(self):
        barrier = Barrier(2)
        class RacingStore(CheckedMemory):
            def commit(inner, before, after, checks=()):
                barrier.wait(timeout=5)
                return super(RacingStore, inner).commit(before, after, checks)
        self.store = RacingStore([legacy.environment()])
        snapshot = {'environment': deepcopy(self.env), 'lifecycle': None, 'operation': None}
        life = self.controller(snapshot=rc.digest(snapshot))
        ordinary_binding = legacy.binding('foundation')
        ordinary = self.controller(ordinary_binding, ordinary=True)
        with ThreadPoolExecutor(max_workers=2) as pool:
            futures = [pool.submit(life.execute, 'begin-lifecycle'), pool.submit(ordinary.execute, 'reserve', binding=ordinary_binding)]
            results = [f.result() for f in futures]
        self.assertEqual(sum(r['status'] == 'COMMITTED' for r in results), 1, results)
        self.assertEqual(sum(self.env.get(k) is not None for k in ('active_operation_id', 'active_lifecycle_id')), 1)

    def test_lost_claim_ack_keeps_owner_but_never_grants_on_lookup(self):
        self.begin();b = self.step();self.run_command('reserve', b)
        commit = self.store.commit
        def uncertain(before, after, checks=()):
            commit(before, after, checks)
            raise rc.StoreUncertain('WRITE_ACKNOWLEDGEMENT_UNKNOWN')
        self.store.commit = uncertain
        result = self.run_command('claim-execution', b)
        self.assertEqual(result['status'], 'UNCERTAIN')
        self.assertFalse(result['execution_allowed'])
        self.store.commit = commit
        self.assertFalse(self.run_command('claim-execution', b)['execution_allowed'])
        self.assertTrue(self.life['execution_started'])
        self.assertIsNotNone(self.env['active_operation_id'])

    def test_reviewed_snapshot_change_rejects_recovery(self):
        self.begin();b = self.step();claim = self.claim(b)
        e = self.evidence(b, claim, recovery='RETRY_REQUIRED')
        result = self.controller(b, e, '0' * 64).execute('resolve', binding=b, evidence=e)
        self.assertEqual(result['status'], 'REJECTED')
        self.assertIsNotNone(self.env['active_operation_id'])

    def test_same_lifecycle_claim_race_grants_execution_once(self):
        self.begin();b = self.step();self.run_command('reserve', b)
        barrier = Barrier(2);commit = self.store.commit
        def racing(before, after, checks=()):
            barrier.wait(timeout=5)
            return commit(before, after, checks)
        self.store.commit = racing
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda _: self.run_command('claim-execution', b), range(2)))
        self.assertEqual(sum(r['execution_allowed'] for r in results), 1, results)

    def test_legacy_release_works_after_cancel_and_old_history_is_preserved(self):
        old = legacy.binding('foundation')
        c = self.controller(old, ordinary=True)
        self.assertEqual(c.execute('reserve', binding=old)['status'], 'COMMITTED')
        self.assertEqual(c.execute('cancel-before-execution', binding=old)['status'], 'COMMITTED')
        history = deepcopy(self.store.records['OPERATION#' + rc.operation_id(old)])
        self.begin();self.run_command('cancel-lifecycle', evidence=self.closeout('cancel-lifecycle'))
        new = legacy.binding('foundation', run_id='new')
        self.assertEqual(self.controller(new, ordinary=True).execute('reserve', binding=new)['status'], 'COMMITTED')
        self.assertEqual(self.store.records['OPERATION#' + rc.operation_id(old)], history)


    def test_unfinished_lifecycle_cannot_close_or_be_replaced(self):
        self.begin()
        self.assertEqual(self.run_command('complete-lifecycle', evidence=self.closeout('complete-lifecycle'))['status'], 'REJECTED')
        owner = self.env['active_lifecycle_id']
        self.intent['request']['run_id'] = 'different-dispatch'
        self.assertEqual(self.controller().execute('begin-lifecycle')['status'], 'REJECTED')
        self.assertEqual(self.env['active_lifecycle_id'], owner)

    def test_missing_continuation_history_cannot_authorize_foundation(self):
        self.begin();b = self.step();claim = self.finish_step(b, failed=True)
        self.run_command('resolve', b, self.evidence(b, claim, recovery='RETRY_REQUIRED'))
        self.finish_step(self.step(mode='CONTINUATION', predecessor=claim['operation_id']))
        del self.store.records['OPERATION#' + claim['operation_id']]
        self.assertEqual(self.run_command('reserve', self.step('foundation'))['status'], 'REJECTED')

    def test_other_application_receipt_cannot_satisfy_inventory(self):
        self.intent['applications']['billing'] = target('billing', application='billing')
        self.begin();self.finish_step(self.step())
        self.life['application_results']['billing'] = deepcopy(self.life['application_results']['reports'])
        self.assertEqual(self.run_command('reserve', self.step('foundation'))['status'], 'REJECTED')

    def test_snapshot_read_error_does_not_release_ownership(self):
        self.begin();before = deepcopy(self.store.records)
        def fail(keys):
            raise rc.StoreReadError('unavailable')
        self.store.read = fail
        result = self.controller().execute('status')
        self.assertEqual(result['status'], 'ERROR')
        self.assertFalse(result['execution_allowed'])
        self.assertEqual(before, self.store.records)

    def test_jobs_cannot_share_ledger_or_delete_coordination_table(self):
        for change in ('shared', 'coordination'):
            self.setUp()
            self.intent['applications']['billing'] = target('billing', application='billing')
            self.intent['applications']['billing']['tables']['ledger'] = (
                self.intent['applications']['reports']['tables']['ledger'] if change == 'shared' else SCOPE['table_arn'])
            self.assertEqual(self.controller().execute('begin-lifecycle')['status'], 'REJECTED')
            self.assertEqual(self.env['schema_version'], 1)

    def test_quiescence_expiring_during_identity_read_blocks_claim(self):
        self.begin();b = self.step();self.run_command('reserve', b)
        c = self.controller(b)
        calls = 0
        def clock():
            nonlocal calls
            calls += 1
            return NOW if calls < 3 else '2026-12-11T00:00:00Z'
        c.clock = clock
        result = c.execute('claim-execution', binding=b)
        self.assertFalse(result['execution_allowed'])
        self.assertFalse(self.life['execution_started'])

    def test_execution_requires_protected_context_not_just_caller_binding(self):
        self.begin();b = self.step()
        result = self.controller(b, ordinary=True).execute('reserve', binding=b)
        self.assertEqual(result['status'], 'REJECTED')
        c = self.controller(b, commands={'status'})
        self.assertEqual(c.execute('reserve', binding=b)['status'], 'REJECTED')
        self.assertIsNone(self.env['active_operation_id'])

    def test_lost_begin_ack_never_creates_a_second_lifecycle(self):
        snapshot = {'environment': deepcopy(self.env), 'lifecycle': None, 'operation': None}
        commit = self.store.commit
        def uncertain(before, after, checks=()):
            commit(before, after, checks)
            raise rc.StoreUncertain('unknown')
        self.store.commit = uncertain
        result = self.controller(snapshot=rc.digest(snapshot)).execute('begin-lifecycle')
        self.assertEqual(result['status'], 'UNCERTAIN')
        self.store.commit = commit
        self.assertEqual(self.run_command('begin-lifecycle')['status'], 'ALREADY_RECORDED')
        self.assertEqual(len([k for k in self.store.records if k.startswith('LIFECYCLE#')]), 1)


class DynamoLifecycleTests(unittest.TestCase):
    def test_three_records_and_prerequisite_share_one_conditional_transaction(self):
        client = boto3.client('dynamodb', region_name='us-east-1', aws_access_key_id='test', aws_secret_access_key='test',
                              config=Config(**rc.dynamodb_client_config()))
        store = rc.DynamoStore(client, SCOPE['table_arn'])
        before = [dict(pk='ENVIRONMENT', revision=2), dict(pk='LIFECYCLE#id', revision=3), None]
        after = [dict(pk='ENVIRONMENT', revision=3), dict(pk='LIFECYCLE#id', revision=4), dict(pk='OPERATION#id', state='RESERVED')]
        checks = [{'ConditionCheck': {'TableName': 'job-gate', 'Key': {'pk': {'S': 'gate'}}, 'ConditionExpression': 'attribute_exists(pk)'}}]
        captured = []
        client.meta.events.register('before-parameter-build.dynamodb.TransactWriteItems', lambda params, **_: captured.append(deepcopy(params)))
        with Stubber(client) as stub:
            stub.add_response('transact_write_items', legacy.ACK, {'TransactItems': ANY, 'ClientRequestToken': ANY})
            store.commit(before, after, checks)
        transaction = captured[0]['TransactItems']
        self.assertEqual(len(transaction), 4)
        self.assertEqual(transaction[-1], checks[0])
        self.assertIn('attribute_not_exists', transaction[2]['Put']['ConditionExpression'])
        self.assertIn('revision', transaction[0]['Put']['ExpressionAttributeNames'].values())

    def test_identity_reads_real_table_incarnation_without_mutation(self):
        client = boto3.client('dynamodb', region_name='us-east-1', aws_access_key_id='test', aws_secret_access_key='test',
                              config=Config(**rc.dynamodb_client_config()))
        store = rc.DynamoStore(client, SCOPE['table_arn'])
        with Stubber(client) as stub:
            stub.add_response('describe_table', {'Table': {'TableArn': SCOPE['table_arn'], 'TableId': TABLE_ID, 'TableStatus': 'ACTIVE'}},
                              {'TableName': SCOPE['table_arn']})
            self.assertEqual(store.identity(), {'table_arn': SCOPE['table_arn'], 'table_id': TABLE_ID, 'restored': False})


if __name__ == '__main__':
    unittest.main()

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

    def record_launcher_stage(self, job='promote-launcher', **outcome):
        # Model an independently approved intermediate executor. A successful
        # promotion still awaits release verification. Ordinary terminal Apply
        # remains covered separately by the two-release test below.
        self.binding['executor']['job'] = job
        self.assertEqual(self.execute('reserve')['status'], 'COMMITTED')
        claim = self.execute('claim-execution')
        self.assertEqual(claim['status'], 'EXECUTION_GRANTED')
        self.assertTrue(claim['execution_allowed'])
        return self.record_stage_outcome(self.binding, claim, **outcome)

    def record_stage_outcome(self, binding, claim, **outcome):
        release = old.CoordinatorTests()
        release.setUp()
        release.binding = deepcopy(binding)
        evidence = release.evidence(claim, **outcome)
        coordinator = release.coordinator(store=self.store, evidence=evidence)
        coordinator.job_reader = self.reader
        result = coordinator.execute('record-outcome', binding=binding, evidence=evidence,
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

    def stage_snapshot(self):
        environment, operation = self.store.read(['ENVIRONMENT', 'OPERATION#' + rc.operation_id(self.binding)])
        return {'environment': environment, 'operation': operation}

    def promotion_binding(self):
        binding = deepcopy(self.binding)
        binding['executor']['job'] = 'promote-launcher'
        binding['approval'] = {'uri': 'protected://review/promotion', 'sha256': '6'*64}
        binding['artifact'].update(version_id='promotion-version', plan_sha256='7'*64, bundle_sha256='8'*64)
        return binding

    def acceptance(self, snapshot):
        operation = snapshot['operation']
        return {'kind': 'release-acceptance', 'acceptance': 'PASSED',
                'reference': {'uri': 'protected://review/acceptance', 'sha256': '9'*64},
                'operation_id': operation['operation_id'], 'binding_sha256': operation['binding_sha256'],
                'execution_claim_id': operation['execution_claim_id'],
                'stages_sha256': rc.digest({'registration': operation['registration'], 'promotion': operation['evidence']})}

    def stage_status(self):
        context = rc.TrustedContext(old.SCOPE, old.PARAMETER, frozenset({'status'}))
        controller = rc.Coordinator(self.store, context, lambda _: old.SSM)
        return controller.execute('status', identifier=rc.operation_id(self.binding))

    def stage_command(self, command, reviewed, *, binding=None, evidence=None, publication=old.SSM,
                      commands=None, reader=True, claim=None):
        binding = binding or reviewed['operation']['binding']
        context = rc.TrustedContext(old.SCOPE, old.PARAMETER, frozenset(commands or {command}),
                                    binding, evidence, rc.digest(reviewed))
        controller = rc.Coordinator(self.store, context, lambda _: publication,
                                    job_reader=self.reader if reader else None)
        return controller.execute(command, binding=binding, evidence=evidence,
                                  execution_claim_id=claim or reviewed['operation']['execution_claim_id'])

    def test_registration_and_promotion_use_one_owner_and_two_fresh_claims_until_acceptance(self):
        first = self.record_launcher_stage('register-worker')
        prior = self.stage_snapshot()
        self.assertEqual(first['state'], 'STAGE_SUCCEEDED')
        promotion = self.promotion_binding()
        claim = self.stage_command('claim-stage', prior, binding=promotion)
        self.assertEqual(claim['status'], 'EXECUTION_GRANTED', claim)
        self.assertTrue(claim['execution_allowed'])
        self.assertEqual(claim['operation_id'], first['operation_id'])
        self.assertNotEqual(claim['execution_claim_id'], first['execution_claim_id'])
        self.assertEqual(claim['binding_sha256'], rc.digest(promotion))
        self.assertEqual(self.stage_snapshot()['operation']['registration'], prior['operation'])
        self.assertFalse(self.stage_command('claim-stage', prior, binding=promotion)['execution_allowed'])
        self.assertFalse(self.execute('claim-execution', binding=promotion)['execution_allowed'])
        self.record_stage_outcome(promotion, claim)
        promoted = self.stage_snapshot()
        self.assertEqual(promoted['environment']['active_operation_id'], first['operation_id'])
        self.assertEqual(self.competing_release()['reason'], 'ENVIRONMENT_BUSY')
        decision = self.acceptance(promoted)
        accepted = self.stage_command('accept-release', promoted, evidence=decision)
        self.assertEqual((accepted['state'], accepted['outcome']), ('COMPLETED', 'SUCCEEDED'))
        self.assertFalse(accepted['execution_allowed'])
        self.assertIsNone(accepted['active_operation_id'])
        self.assertEqual(self.stage_snapshot()['operation']['release_acceptance'], decision)
        self.assertEqual(self.stage_status()['outcome'], 'SUCCEEDED')
        self.assertEqual(self.f.memory.data['gate']['state'], 'CLOSED')
        self.assertEqual([len(checks) for checks in self.store.actions], [2]*6)
        self.assertEqual(self.competing_release()['status'], 'COMMITTED')
        owned = deepcopy(self.store.records)
        self.assertNotEqual(self.stage_command('accept-release', promoted, evidence=decision)['status'], 'COMMITTED')
        self.assertEqual(self.store.records, owned)

    def test_accepted_history_requires_both_intact_stage_receipts(self):
        self.record_launcher_stage('register-worker')
        promotion = self.promotion_binding()
        claim = self.stage_command('claim-stage', self.stage_snapshot(), binding=promotion)
        self.record_stage_outcome(promotion, claim)
        snapshot = self.stage_snapshot()
        accepted = self.stage_command('accept-release', snapshot, evidence=self.acceptance(snapshot))
        self.assertEqual(accepted['outcome'], 'SUCCEEDED')
        record = self.stage_snapshot()['operation']
        for field in ('registration', 'prior_evidence', 'promotion_evidence', 'release_acceptance', 'duplicate_claim'):
            changed = deepcopy(record)
            if field in ('registration', 'release_acceptance'):
                changed[field] = None
            elif field == 'duplicate_claim':
                changed['registration']['execution_claim_id'] = changed['execution_claim_id']
            else:
                stage = changed['registration'] if field == 'prior_evidence' else changed
                stage['evidence']['reference']['sha256'] = '0'*64
            with self.subTest(field=field):
                self.store.records[changed['pk']] = changed
                result = self.stage_status()
                self.assertEqual(result['reason'], 'INVALID_INPUT_OR_RECORD')
                self.assertFalse(result['execution_allowed'])

    def test_stage_requires_a_first_attempt_and_one_matching_drained_target(self):
        self.binding['executor']['job'] = 'promote-launcher'
        for change in ('attempt', 'target', 'jobs', 'mode', 'foundation'):
            candidate = deepcopy(self.binding)
            if change == 'attempt':
                candidate['executor']['run_attempt'] = 2
            elif change == 'target':
                candidate['target_id'] = 'other-dev'
            elif change == 'jobs':
                candidate['jobs'] = []
            elif change == 'mode':
                candidate['mode'] = 'destroy'
            else:
                candidate.update(kind='foundation', foundation=None)
            with self.subTest(change=change):
                self.assertNotEqual(self.execute('reserve', binding=candidate)['status'], 'COMMITTED')
        self.assertFalse(self.store.actions)

    def test_stage_handoff_requires_fresh_approval_plan_artifact_and_unchanged_release(self):
        self.record_launcher_stage('register-worker')
        reviewed = self.stage_snapshot()
        for field in ('approval', 'plan_sha256', 'bundle_sha256', 'version_id', 'bucket', 'source_revision',
                      'backend', 'workflow_sha', 'closure_id', 'job'):
            binding = self.promotion_binding()
            if field == 'approval':
                binding['approval'] = self.binding['approval']
            elif field in ('plan_sha256', 'bundle_sha256', 'version_id'):
                binding['artifact'][field] = self.binding['artifact'][field]
            elif field == 'bucket':
                binding['artifact']['bucket'] = 'other-plans'
            elif field == 'source_revision':
                binding[field] = '1'*40
            elif field == 'backend':
                binding[field]['key'] = 'other.tfstate'
            elif field == 'closure_id':
                binding['jobs'][0][field] = '1'*64
            else:
                binding['executor'][field] = 'apply' if field == 'job' else '1'*40
            with self.subTest(field=field):
                result = self.stage_command('claim-stage', reviewed, binding=binding)
                self.assertFalse(result['execution_allowed'])
                self.assertEqual(self.stage_snapshot(), reviewed)
        result = self.stage_command('accept-release', reviewed, evidence=self.acceptance(reviewed))
        self.assertNotEqual(result['status'], 'COMMITTED')
        self.assertEqual(self.stage_snapshot(), reviewed)

    def test_registration_cannot_be_claimed_twice_when_promotion_ack_is_lost(self):
        self.record_launcher_stage('register-worker')
        reviewed = self.stage_snapshot()
        self.store.lose_ack = True
        promotion = self.promotion_binding()
        result = self.stage_command('claim-stage', reviewed, binding=promotion)
        self.assertEqual(result['status'], 'UNCERTAIN')
        self.assertFalse(result['execution_allowed'])
        self.store.lose_ack = False
        current = self.stage_snapshot()
        self.assertEqual(current['operation']['state'], 'EXECUTION_CLAIMED')
        for snapshot in (reviewed, current):
            again = self.stage_command('claim-stage', snapshot, binding=promotion)
            self.assertFalse(again['execution_allowed'])
            self.assertEqual(rc.exit_code(again), 1)
        self.assertFalse(self.execute('claim-execution', binding=promotion)['execution_allowed'])
        self.assertEqual(len(self.store.actions), 4)

    def test_competing_stage_claims_have_one_winner(self):
        self.record_launcher_stage('register-worker')
        reviewed = self.stage_snapshot()
        other = self.promotion_binding()
        other['artifact'].update(version_id='competing', plan_sha256='3'*64, bundle_sha256='4'*64)
        other['approval']['sha256'] = '5'*64
        def win():
            self.store.before_commit = None
            self.assertTrue(self.stage_command('claim-stage', reviewed, binding=other)['execution_allowed'])
        self.store.before_commit = win
        lost = self.stage_command('claim-stage', reviewed, binding=self.promotion_binding())
        self.assertFalse(lost['execution_allowed'])
        self.assertEqual(lost['reason'], 'CONDITIONAL_WRITE_REJECTED')
        self.assertEqual(self.stage_snapshot()['operation']['binding'], other)

    def test_stage_handoff_requires_reviewed_snapshot_and_atomic_drain(self):
        self.record_launcher_stage('register-worker')
        reviewed = self.stage_snapshot()
        promotion = self.promotion_binding()
        context = rc.TrustedContext(old.SCOPE, old.PARAMETER, frozenset({'claim-stage'}), promotion)
        controller = rc.Coordinator(self.store, context, lambda _: old.SSM, job_reader=self.reader)
        result = controller.execute('claim-stage', binding=promotion,
                                    execution_claim_id=reviewed['operation']['execution_claim_id'])
        self.assertFalse(result['execution_allowed'])
        self.assertEqual(self.stage_snapshot(), reviewed)
        self.store.before_commit = lambda: self.f.memory.data['gate'].update(state='OPEN')
        result = self.stage_command('claim-stage', reviewed, binding=promotion)
        self.assertEqual(result['reason'], 'CONDITIONAL_WRITE_REJECTED')
        self.assertFalse(result['execution_allowed'])
        self.assertEqual(self.stage_snapshot(), reviewed)

    def test_acceptance_binds_independent_evidence_claim_snapshot_and_publication(self):
        self.record_launcher_stage()
        reviewed = self.stage_snapshot()
        decision = self.acceptance(reviewed)
        for field, value in (('stages_sha256', '0'*64), ('execution_claim_id', 'stale'),
                             ('binding_sha256', '1'*64), ('operation_id', '2'*64),
                             ('reference', reviewed['operation']['evidence']['reference']), ('acceptance', 'FAILED')):
            with self.subTest(field=field):
                bad = dict(decision, **{field: value})
                self.assertNotEqual(self.stage_command('accept-release', reviewed, evidence=bad)['status'], 'COMMITTED')
        for change in (dict(claim='stale'), dict(commands={'record-outcome'}), dict(reader=False),
                       dict(publication=dict(old.SSM, Version=8))):
            result = self.stage_command('accept-release', reviewed, evidence=decision, **change)
            self.assertNotEqual(result['status'], 'COMMITTED')
        stale = deepcopy(reviewed)
        stale['environment']['revision'] -= 1
        self.assertEqual(self.stage_command('accept-release', stale, evidence=decision)['reason'], 'REVIEWED_SNAPSHOT_CHANGED')
        self.assertEqual(self.stage_snapshot(), reviewed)

    def test_acceptance_rechecks_closure_and_accounting_in_owner_transaction(self):
        self.record_launcher_stage()
        reviewed = self.stage_snapshot()
        self.store.before_commit = lambda: self.f.memory.data['accounting'].update(occupied_slots=1)
        result = self.stage_command('accept-release', reviewed, evidence=self.acceptance(reviewed))
        self.assertEqual(result['reason'], 'CONDITIONAL_WRITE_REJECTED')
        self.assertEqual(self.stage_snapshot(), reviewed)
        self.f.memory.data['accounting']['occupied_slots'] = 0
        self.f.memory.data['gate']['closure']['id'] = '1'*64
        result = self.stage_command('accept-release', reviewed, evidence=self.acceptance(reviewed))
        self.assertEqual(result['reason'], 'JOB_PRECONDITIONS_NOT_SATISFIED')
        self.assertEqual(self.stage_snapshot(), reviewed)

    def test_direct_promotion_replay_and_lost_acceptance_ack_never_grant_execution(self):
        self.record_launcher_stage()
        reviewed = self.stage_snapshot()
        evidence = reviewed['operation']['evidence']
        replay = self.stage_command('record-outcome', reviewed, evidence=evidence)
        self.assertEqual(replay['status'], 'ALREADY_RECORDED')
        self.assertFalse(replay['execution_allowed'])
        conflict = self.stage_command('record-outcome', reviewed, evidence=dict(evidence, acceptance='FAILED'))
        self.assertEqual(conflict['reason'], 'OUTCOME_CONFLICT')
        cancel = self.stage_command('cancel-before-execution', reviewed)
        self.assertEqual(cancel['reason'], 'EXECUTION_MAY_HAVE_STARTED')
        self.assertEqual(self.stage_snapshot(), reviewed)
        self.store.lose_ack = True
        decision = self.acceptance(reviewed)
        lost = self.stage_command('accept-release', reviewed, evidence=decision)
        self.assertEqual(lost['status'], 'UNCERTAIN')
        self.assertFalse(lost['execution_allowed'])
        self.store.lose_ack = False
        status = self.stage_status()
        self.assertEqual(status['outcome'], 'SUCCEEDED')
        self.assertFalse(status['execution_allowed'])
        self.assertIsNone(status['active_operation_id'])
        self.assertFalse(self.execute('claim-execution')['execution_allowed'])
        self.assertEqual(self.f.memory.data['gate']['state'], 'CLOSED')
        self.assertEqual(len(self.store.actions), 4)

    def test_uncertain_stage_requires_reviewed_recovery_and_cannot_be_accepted(self):
        self.record_launcher_stage(execution_status='UNKNOWN', terraform_exit_code=None, acceptance='UNKNOWN')
        reviewed = self.stage_snapshot()
        denied = self.stage_command('accept-release', reviewed, evidence=self.acceptance(reviewed))
        self.assertNotEqual(denied['status'], 'COMMITTED')
        recovery = {'kind': 'recovery', 'operation_id': reviewed['operation']['operation_id'],
                    'binding_sha256': reviewed['operation']['binding_sha256'], 'reference': old.REFERENCE,
                    'foundation_disposition': 'PRESERVE', 'executor_fenced': True, 'effects_reconciled': True}
        for field in ('executor_fenced', 'effects_reconciled'):
            bad = dict(recovery, **{field: False})
            self.assertNotEqual(self.stage_command('resolve', reviewed, evidence=bad)['status'], 'COMMITTED')
        self.assertEqual(self.stage_snapshot(), reviewed)
        resolved = self.stage_command('resolve', reviewed, evidence=recovery)
        self.assertEqual(resolved['outcome'], 'RECOVERED')
        self.assertIsNone(resolved['active_operation_id'])
        self.assertFalse(self.execute('claim-execution')['execution_allowed'])

    def recovery_operator(self, **assessment):
        """Prepare an independently reviewed operator command against the current release."""
        ops = control.ops
        operator = ops.OperatorTests()
        operator.setUp()
        self.addCleanup(operator.doCleanups)
        operator.prepare('resolve')
        operator.store = self.store
        operator.identifier = rc.operation_id(self.binding)
        reviewed = ops.runner.snapshot(operator.selected, self.store, operator.identifier)
        operator.evidence.update(operation_id=operator.identifier, snapshot_sha256=rc.digest(reviewed))
        operator.evidence['assessment'].update(assessment)
        table = ops.runner.table_identity(operator.selected, operator.ddb)
        operator.packet = ops.runner.make_candidate(operator.selected, operator.execution, 'resolve', operator.identifier,
                                                    operator.evidence_id, table, reviewed, operator.evidence, ops.NOW)
        return operator

    def test_operator_can_reconcile_unaccepted_promotion_only_with_maintained_fence(self):
        self.record_launcher_stage()
        reviewed = self.stage_snapshot()
        with self.assertRaisesRegex(rm.ManifestError, 'RECOVERY_NOT_ESTABLISHED'):
            self.recovery_operator(fence_maintained=False)
        self.assertEqual(self.stage_snapshot(), reviewed)
        result = self.recovery_operator().mutate()['result']
        self.assertEqual(result['outcome'], 'RECOVERED')
        self.assertFalse(result['execution_allowed'])
        self.assertIsNone(self.stage_status()['active_operation_id'])
        self.assertIsNone(self.stage_snapshot()['operation']['release_acceptance'])
        self.assertEqual(self.f.memory.data['gate']['state'], 'CLOSED')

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

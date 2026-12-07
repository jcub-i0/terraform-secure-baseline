#!/usr/bin/env python3
"""Recovery safety regressions; no live DynamoDB, IAM, ECS or fencing proof."""
from copy import deepcopy
from datetime import datetime, timezone, timedelta
import importlib.util
from io import BytesIO
import json
from pathlib import Path
import re
import sys
import unittest
from unittest.mock import Mock, patch

import boto3
from botocore.config import Config
from botocore.exceptions import ReadTimeoutError
from botocore.stub import Stubber, ANY

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT/'scripts/deployment'), str(ROOT/'modules/ecs_job_broker/tests')]
import job_recovery as core
import job_recovery_control as runner
import job_admission as gates
import release_coordinator as rc
import release_manifest as rm
import test_admission
from broker import _duplicate_result, Disposition
from types import SimpleNamespace


def fixture(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), ROOT/f'scripts/tests/{name}.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

old = fixture('test-release-coordinator')
manifest = fixture('test-release-manifest')
NOW = datetime(2026, 12, 5, 12, tzinfo=timezone.utc)
REFERENCE = {'uri': 'protected://synthetic/qualified-recovery', 'sha256': 'e'*64}
EMPTY = rc.canonical({'schema_version': 1, 'targets': {}})


class AtomicModel:
    """Evaluate the small conditional/update subset emitted by these transactions.

    This exercises competing writers against one atomic model, not AWS semantics.
    Unknown expressions fail the test rather than silently passing conditions.
    """
    def __init__(self, snapshot, tables):
        self.tables = tables
        self.rows = {}
        self.identities = {}
        self.calls = []
        self.before_commit = None
        self.lose_ack = False
        self.add(snapshot)

    def add(self, snapshot):
        for name, value in snapshot.items():
            if value is None:
                continue
            table = self.tables['coordination' if name == 'environment' else 'gate' if name == 'gate' else 'ledger']['table_arn']
            identity = (table, value['pk'])
            self.rows[identity] = deepcopy(value)
            self.identities[name] = identity

    def read(self, command='status', identifier=None):
        result = {name: deepcopy(self.rows[key]) for name, key in self.identities.items()}
        item = result.get('request')
        if item and item.get('task_arn'):
            key = (self.tables['ledger']['table_arn'], core._key('task', item['application_id'], item['environment'], item['task_arn']))
            result['lookup'] = deepcopy(self.rows.get(key))
        return result

    def commit(self, actions):
        self.calls.append(deepcopy(actions))
        if self.before_commit:
            hook = self.before_commit
            self.before_commit = None
            hook(self)
        writes = {}
        for entry in actions:
            kind, action = next(iter(entry.items()))
            identity = (action['TableName'], (action['Item'] if kind == 'Put' else action['Key'])['pk']['S'])
            previous = self.rows.get(identity, {})
            names = action.get('ExpressionAttributeNames', {})
            values = core.plain_item(action.get('ExpressionAttributeValues', {}))
            def value(token):
                return previous.get(names[token]) if token.startswith('#') else values[token]
            for clause in action['ConditionExpression'].split(' AND '):
                if match := re.fullmatch(r'attribute_not_exists\((#\w+)\)', clause):
                    passed = names[match[1]] not in previous
                elif match := re.fullmatch(r'(#\w+) (=|>=|>) ([#:]\w+)', clause):
                    left, right = value(match[1]), value(match[3])
                    passed = names[match[1]] in previous and {'=': lambda: left == right, '>=': lambda: left >= right, '>': lambda: left > right}[match[2]]()
                else:
                    raise AssertionError('Unsupported model condition: ' + clause)
                if not passed:
                    raise rc.StoreRejected('CONDITIONAL_CHECK_FAILED')
            if kind == 'Put':
                writes[identity] = core.plain_item(action['Item'])
            elif kind == 'Update':
                after = deepcopy(previous)
                expression = action['UpdateExpression']
                for mode, body in re.findall(r'(SET|ADD|REMOVE) (.*?)(?= (?:SET|ADD|REMOVE) |$)', expression):
                    for part in body.split(', '):
                        if mode == 'REMOVE':
                            after.pop(names[part], None)
                        elif mode == 'SET':
                            field, token = part.split(' = ')
                            after[names[field]] = values[token]
                        else:
                            field, token = part.split(' ')
                            after[names[field]] += values[token]
                writes[identity] = after
        self.rows.update(writes)
        if self.lose_ack:
            raise rc.StoreUncertain('lost reply')


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        self.target = rm.resolve_target(manifest.REGISTRY, origin=manifest.ORIGIN, target_id='reports-dev', mode='apply')['configuration']
        self.execution = dict(manifest.EXECUTION, workflow_ref='example/platform/.github/workflows/job-recovery.yml@refs/heads/main', workflow_sha='d'*40, job='mutate', actor_id=44)
        key = 'arn:aws:kms:us-east-1:123456789012:key/'
        self.policy = {'inspection_environment': 'reports-recovery-inspect', 'environment': 'reports-recovery-mutate',
                       'inspection_role_arn': 'arn:aws:iam::123456789012:role/job-recovery/unit-dev-reports-job-recovery-inspect',
                       'role_arn': 'arn:aws:iam::123456789012:role/job-recovery/unit-dev-reports-job-recovery-mutate',
                       'gate_cmk_arn': key+'gate', 'ledger_cmk_arn': key+'ledger', 'cluster_arn': 'arn:aws:ecs:us-east-1:123456789012:cluster/shared',
                       'authorized_user_ids': [44,55], 'qualification': REFERENCE}
        self.coordinators = rc.canonical({self.target['coordination']['table_arn']: {'environment': 'coordinator', 'cmk_arn': key+'coordinator'}})
        self.selected = self.select()
        self.tables = {name: {'table_arn': value['table_arn'], 'table_id': name+'-incarnation'} for name, value in self.selected['tables'].items()}
        admission = test_admission.AdmissionTests();admission.setUp()
        admission.document.update(application_id='reports', environment='dev')
        self.prepared = admission.prepare()
        request = core.plain_item(admission.request_item(self.prepared))
        scope = gates.scope(self.target)
        gate = {'pk': gates.keys(self.target)['gate'], 'schema_version': 1, 'record_type': 'GATE', 'scope': scope,
                'state': 'CLOSED', 'admission_generation': None, 'catalog_sha256': None, 'initialization_id': 'a'*64,
                'execution_ledger_arn': self.tables['ledger']['table_arn'], 'tables': {k: self.tables[k] for k in ('gate','ledger')},
                'revision': 4, 'approval_binding': None, 'closure': {'id':'b'*64, 'phase':'CLOSED'},
                'last_decision': {'decision_id':'c'*64, 'reference':REFERENCE}, 'updated_at':NOW.isoformat()}
        accounting = {'pk': gates.keys(self.target)['accounting'], 'schema_version':1, 'record_type':'ACCOUNTING', 'scope':scope,
                      'initialization_id':'a'*64, 'unresolved_launches':1, 'occupied_slots':1}
        slot = {'pk': core._key('slot','reports','dev','archive'), 'schema_version':1,'record_type':'SLOT','state':'OCCUPIED',
                'request_pk':request['pk'],'attempt_id':request['attempt_id'],'job_key':'archive'}
        self.snapshot = {'gate':gate,'accounting':accounting,'environment':old.environment(),'request':request,'slot':slot}
        self.model = AtomicModel(self.snapshot,self.tables)
        self.source = {'schema_version':1,'scope':scope,'request_pk':request['pk'],'attempt_id':request['attempt_id'],
                       'owner_invocation_id':request['owner_invocation_id'],'dispatch_id':'dispatch-1',
                       'launch_sha256':rc.digest(json.loads(request['run_task_request_json'])),
                       'launcher_role_arn':json.loads(request['intent_json'])['launcher_role_arn'],'qualification':REFERENCE,
                       'fence':{'owner_invocation_id':request['owner_invocation_id'],'dispatch_id':'dispatch-1',
                                'executor_termination':REFERENCE,'dispatch_resolution':REFERENCE}}
        launch=json.loads(request['run_task_request_json'])
        self.task={'taskArn':'arn:aws:ecs:us-east-1:123456789012:task/shared/'+'a'*32,'clusterArn':launch['cluster'],
                   'taskDefinitionArn':launch['taskDefinition'],'startedBy':request['attempt_id'],'lastStatus':'RUNNING'}
        self.source.update(kind='RUN_TASK_RESPONSE', response={'ResponseMetadata':{'HTTPStatusCode':200,'RetryAttempts':0,'RequestId':'run-request'},'tasks':[self.task],'failures':[]})

    def select(self, policy=None, **changes):
        args=dict(raw=rc.canonical({'schema_version':1,'targets':{'reports-dev':policy or self.policy}}),applications=manifest.REGISTRY,
                  coordinators=self.coordinators,other_registries=[EMPTY],identifier='reports-dev',execution=self.execution)
        args.update(changes);return runner.select_target(**args)

    def claimed(self, state='LAUNCH_UNKNOWN'):
        self.snapshot['request'].update(status=state,dispatch_id='dispatch-1')
        self.model=AtomicModel(self.snapshot,self.tables)

    def outcome(self, command='record-launch', source=None):
        return core.observation(command,self.model.read()['request'],source or self.source,self.task if command != 'resolve-no-launch' else None)

    def context(self, command, snapshot=None):
        return core.TrustedContext(self.target,self.tables,command,'d'*64,REFERENCE,rc.digest(snapshot or self.model.read()))

    def execute(self, command, outcome=None, context=None):
        return core.execute(self.model,context or self.context(command),self.snapshot['request']['pk'],outcome)

    def accepted(self):
        self.claimed();self.assertEqual(self.execute('record-launch',self.outcome())['status'],'COMMITTED')

    def evidence(self, command, source=None):
        snapshot=self.model.read()
        return {'schema_version':1,'scope':gates.scope(self.target),'tables':self.tables,'command':command,
                'request_pk':snapshot['request']['pk'],'expected_snapshot_sha256':rc.digest(snapshot),'closure_id':snapshot['gate']['closure']['id'],
                'attestor_user_id':44,'valid_until':(NOW+timedelta(hours=1)).isoformat(),'qualification':REFERENCE,'source':source,'references':[REFERENCE]}

    def test_cancel_unclaimed_atomically_releases_both_counters_and_blocks_late_claim(self):
        result=self.execute('cancel-unclaimed');self.assertEqual(result['status'],'COMMITTED',result)
        snapshot=self.model.read();self.assertEqual(snapshot['request']['status'],'CANCELLED_BEFORE_DISPATCH')
        self.assertEqual(snapshot['slot']['state'],'FREE');self.assertEqual(snapshot['accounting']['unresolved_launches'],0)
        self.assertEqual(snapshot['accounting']['occupied_slots'],0)
        from dispatch import _transaction
        actions=self.prepared.transaction_request()['TransactItems']
        claim=_transaction(actions[1]['Put'],actions[2]['Update'],actions[3]['Update'],'late-dispatch')['TransactItems']
        # Adapt fixture table names only; the real broker claim condition is unchanged.
        for action in claim:next(iter(action.values()))['TableName']=self.tables['ledger']['table_arn']
        with self.assertRaises(rc.StoreRejected):self.model.commit(claim)

    def test_claim_wins_before_cancellation_transaction(self):
        self.model.before_commit=lambda model:model.rows[model.identities['request']].update(status='DISPATCHING',dispatch_id='winner')
        self.assertEqual(self.execute('cancel-unclaimed')['status'],'REJECTED')
        self.assertEqual(self.model.read()['accounting']['occupied_slots'],1)

    def test_cancellation_duplicate_is_acknowledged_without_launch_authority(self):
        self.execute('cancel-unclaimed')
        admitted=SimpleNamespace(original_request_json=json.dumps(core.typed_item(self.model.read()['request'])))
        self.assertEqual(_duplicate_result(admitted,self.prepared).disposition,Disposition.ACK)

    def test_exact_duplicate_and_lost_ack_cannot_decrement_twice(self):
        context=self.context('cancel-unclaimed');self.model.lose_ack=True
        self.assertEqual(self.execute('cancel-unclaimed',context=context)['status'],'UNCERTAIN')
        self.model.lose_ack=False
        self.assertEqual(self.execute('cancel-unclaimed',context=context)['status'],'ALREADY_RESOLVED')
        self.assertEqual(len(self.model.calls),1)
        self.assertEqual(self.model.read()['accounting']['occupied_slots'],0)

    def test_record_launch_creates_lookup_and_retains_occupied_slot(self):
        self.accepted();snapshot=self.model.read()
        self.assertEqual(snapshot['request']['status'],'LAUNCH_ACCEPTED')
        self.assertEqual(snapshot['accounting']['unresolved_launches'],0)
        self.assertEqual(snapshot['accounting']['occupied_slots'],1)
        self.assertEqual(snapshot['lookup']['attempt_id'],snapshot['request']['attempt_id'])

    def test_stopped_task_releases_only_occupied_counter_once(self):
        self.accepted();self.task['lastStatus']='STOPPED';self.source['kind']='TASK_STOPPED'
        context=self.context('record-stopped');result=self.execute('record-stopped',self.outcome('record-stopped'),context)
        self.assertEqual(result['status'],'COMMITTED',result)
        self.assertEqual(self.model.read()['accounting']['occupied_slots'],0)
        self.assertEqual(self.execute('record-stopped',self.outcome('record-stopped'),context)['status'],'ALREADY_RESOLVED')

    def test_nonzero_exit_releases_capacity_without_claiming_success(self):
        self.accepted();self.task.update(lastStatus='STOPPED',containers=[{'name':'worker','exitCode':17,'reason':'private'}]);self.source['kind']='TASK_STOPPED'
        outcome=self.outcome('record-stopped');self.assertEqual(outcome['containers'],[{'name':'worker','exit_code':17}])
        self.assertNotIn('private',rc.canonical(outcome).decode())
        self.assertEqual(self.execute('record-stopped',outcome)['status'],'COMMITTED')

    def test_positive_no_task_rejection_releases_both_counters(self):
        self.claimed();source=deepcopy(self.source);source['response'].update(tasks=[],failures=[{'reason':'RESOURCE:MEMORY'}])
        self.assertEqual(self.execute('resolve-no-launch',self.outcome('resolve-no-launch',source))['status'],'COMMITTED')
        self.assertEqual(self.model.read()['accounting']['unresolved_launches'],0)
        self.assertEqual(self.model.read()['accounting']['occupied_slots'],0)

    def test_empty_tasks_timeout_or_failure_task_arn_never_proves_no_launch(self):
        self.claimed()
        for change in ({'tasks':[],'failures':[]},{'tasks':[],'failures':[{'reason':'unknown','arn':self.task['taskArn']}]},
                       {'ResponseMetadata':{'HTTPStatusCode':500,'RetryAttempts':0,'RequestId':'x'}}):
            with self.subTest(change=change):
                source=deepcopy(self.source);source['response'].update(change)
                with self.assertRaises(gates.Rejected):self.outcome('resolve-no-launch',source)
        self.assertFalse(self.model.calls)

    def test_wrong_task_revision_cluster_or_attempt_rejects_correlation(self):
        self.claimed()
        for field in ('clusterArn','taskDefinitionArn','startedBy'):
            saved=self.task[field];self.task[field]='wrong'
            with self.subTest(field=field),self.assertRaises(gates.Rejected):self.outcome()
            self.task[field]=saved

    def test_legacy_launch_without_started_by_preserves_original_intent(self):
        self.claimed();item=self.model.rows[self.model.identities['request']]
        launch=json.loads(item['run_task_request_json']);launch.pop('startedBy');item['run_task_request_json']=json.dumps(launch)
        core.validate_request(item,self.target)
        self.task.pop('startedBy');self.assertEqual(self.outcome().outcome,core.LaunchOutcome.ACCEPTED)

    def test_duplicate_intent_does_not_include_generated_correlation(self):
        launch=json.loads(self.snapshot['request']['run_task_request_json'])
        intent=json.loads(self.snapshot['request']['intent_json'])
        self.assertNotIn('startedBy',intent['run_task']);self.assertEqual(launch['startedBy'],self.prepared.attempt_id)
        launch['startedBy']='other';self.assertFalse(core.launch_matches(intent,launch,self.prepared.attempt_id))

    def test_closure_owner_slot_and_accounting_races_reject_atomically(self):
        for record,change in [('gate',{'revision':99}),('environment',{'active_operation_id':'e'*64}),
                              ('slot',{'attempt_id':'replacement'}),('accounting',{'occupied_slots':2})]:
            self.model=AtomicModel(self.snapshot,self.tables)
            self.model.before_commit=lambda model,r=record,c=change:model.rows[model.identities[r]].update(c)
            with self.subTest(record=record):
                self.assertEqual(self.execute('cancel-unclaimed')['status'],'REJECTED')
                self.assertEqual(self.model.read()['request']['status'],'REGISTERED')

    def test_active_release_owner_blocks_mutation(self):
        self.model.rows[self.model.identities['environment']]['active_operation_id']='e'*64
        self.assertEqual(self.execute('cancel-unclaimed')['reason'],'DEPLOYMENT_OWNS_ENVIRONMENT')
        self.assertFalse(self.model.calls)

    def test_table_incarnation_change_rejects_history(self):
        tables=deepcopy(self.tables);tables['ledger']['table_id']='restored'
        with self.assertRaises(gates.Rejected):core.validate_snapshot(self.model.read(),self.target,tables,mutation=True)

    def test_lookup_conflict_preserves_unresolved_obligation(self):
        self.claimed();lookup=core._key('task','reports','dev',self.task['taskArn'])
        self.model.rows[(self.tables['ledger']['table_arn'],lookup)]={'pk':lookup,'attempt_id':'another'}
        self.assertEqual(self.execute('record-launch',self.outcome())['status'],'REJECTED')
        self.assertEqual(self.model.read()['accounting']['unresolved_launches'],1)

    def test_inspection_and_mutation_trust_must_be_distinct(self):
        policy=deepcopy(self.policy);policy['environment']=policy['inspection_environment']
        with self.assertRaises(rm.ManifestError):self.select(policy)
        policy=deepcopy(self.policy);policy['inspection_environment']='coordinator'
        with self.assertRaises(rm.ManifestError):self.select(policy)

    def test_rerun_foreign_role_and_cluster_reject_selection(self):
        execution=dict(self.execution,run_attempt=2)
        with self.assertRaises(rm.ManifestError):self.select(execution=execution)
        for key in ('role_arn','inspection_role_arn','cluster_arn'):
            policy=deepcopy(self.policy);policy[key]=policy[key].replace('123456789012','999999999999')
            with self.subTest(key=key),self.assertRaises(rm.ManifestError):self.select(policy)

    def test_source_requires_exact_version_digest_and_encryption(self):
        body=rc.canonical(self.source)
        ref={'bucket':self.target['artifacts']['bucket'],'key':'job-recovery-evidence/reports/sources/attempt.json','version_id':'v1','sha256':rm.sha256(body)}
        response={'VersionId':'v1','ServerSideEncryption':'aws:kms','SSEKMSKeyId':self.target['artifacts']['kms_key_id']}
        storage=Mock();storage.get_object.return_value=response|{'Body':BytesIO(body)}
        self.assertEqual(runner.read_source(self.selected,ref,storage),self.source)
        storage.get_object.return_value=response|{'VersionId':'v2','Body':BytesIO(body)}
        with self.assertRaises(rm.ManifestError):runner.read_source(self.selected,ref,storage)
        ref['key']='plans/reports/secret'
        with self.assertRaises(rm.ManifestError):runner.read_source(self.selected,ref,storage)

    def test_fence_references_are_required_not_boolean_assertions(self):
        self.claimed();evidence=self.evidence('record-launch',{'bucket':self.target['artifacts']['bucket'],'key':'job-recovery-evidence/reports/sources/a','version_id':'v1','sha256':'a'*64})
        source=deepcopy(self.source);source['fence']={'writers_fenced':True}
        with patch.object(runner,'read_source',return_value=source),self.assertRaises(rm.ManifestError):
            runner.observe_source(self.selected,'record-launch',self.model.read(),evidence,Mock(),Mock())

    def test_expired_or_substituted_evidence_rejects_before_mutation(self):
        evidence=self.evidence('cancel-unclaimed')
        for key,value in [('valid_until',(NOW-timedelta(seconds=1)).isoformat()),('closure_id','f'*64),('expected_snapshot_sha256','0'*64),('attestor_user_id',55)]:
            bad=deepcopy(evidence);bad[key]=value
            with self.subTest(key=key),self.assertRaises(rm.ManifestError):runner.evidence_valid(self.selected,self.execution,'cancel-unclaimed',self.prepared.request_pk,self.tables,self.model.read(),bad,NOW)

    def test_candidate_excludes_request_keys_intent_and_source_contents(self):
        packet=runner.candidate(self.selected,self.execution,'cancel-unclaimed',self.prepared.request_pk,'evidence',self.tables,self.model.read(),self.evidence('cancel-unclaimed'),NOW,None)
        output=rc.canonical(packet).decode()
        for private in ('request-001','intent_json','run_task_request_json','logical_producer_id'):self.assertNotIn(private,output)
        self.assertFalse(packet['execution_allowed'])

    def test_inspection_session_never_grants_ledger_mutation(self):
        actions=runner.session_policy('record-launch')['Statement'][0]['Action']
        self.assertNotIn('dynamodb:UpdateItem',actions);self.assertNotIn('s3:PutObject',actions)
        self.assertNotIn('dynamodb:PutItem',runner.session_policy('record-stopped',mutation=True)['Statement'][0]['Action'])
        with self.assertRaises(rm.ManifestError):runner.session_policy('status',mutation=True)

    def test_scan_pages_every_generation_and_reports_continuation(self):
        ddb=Mock();ddb.meta.config.retries={'total_max_attempts':1};ddb.meta.region_name='us-east-1';cursor={'pk':{'S':'request:v1:'+'a'*64}}
        ddb.scan.side_effect=[{'Items':[core.typed_item({'pk':'request:v1:'+'1'*64,'record_type':'REQUEST','status':'DISPATCHING','admission_generation':'old'})],'LastEvaluatedKey':cursor},
                              {'Items':[core.typed_item({'pk':'request:v1:'+'2'*64,'record_type':'REQUEST','status':'LAUNCH_ACCEPTED','admission_generation':'new'})]}]
        store=core.DynamoStore(ddb,self.target,self.tables)
        result=store.discover(pages=1);self.assertFalse(result['scan_complete']);self.assertFalse(result['establishes_drain'])
        result=store.discover(result['next_cursor']);self.assertTrue(result['scan_complete'])
        self.assertEqual(result['requests'][0]['admission_generation'],'new')
        self.assertEqual(ddb.scan.call_args.kwargs['ExclusiveStartKey'],cursor)
        self.assertNotIn('FilterExpression',ddb.scan.call_args.kwargs)

    def test_dynamodb_sdk_wire_accepts_atomic_recovery_and_lost_ack_is_uncertain(self):
        ddb=boto3.client('dynamodb',region_name='us-east-1',aws_access_key_id='synthetic',aws_secret_access_key='synthetic',config=Config(retries={'total_max_attempts':1}))
        actions=core.transition('cancel-unclaimed',self.model.read(),self.target,self.tables,{'command':'cancel-unclaimed','decision_id':'d'*64,'reference':REFERENCE})
        store=core.DynamoStore(ddb,self.target,self.tables)
        with Stubber(ddb) as stub:
            stub.add_response('transact_write_items',old.ACK,{'TransactItems':actions,'ClientRequestToken':ANY})
            store.commit(actions);stub.assert_no_pending_responses()
        ddb=Mock();ddb.meta.config.retries={'total_max_attempts':1};ddb.meta.region_name='us-east-1';ddb.transact_write_items.side_effect=ReadTimeoutError(endpoint_url='https://synthetic.invalid')
        with self.assertRaises(rc.StoreUncertain):core.DynamoStore(ddb,self.target,self.tables).commit(actions)

    def test_approved_mutation_retains_verified_decision_before_writing(self):
        evidence=self.evidence('cancel-unclaimed')
        packet=runner.candidate(self.selected,self.execution,'cancel-unclaimed',self.prepared.request_pk,'decision',self.tables,self.model.read(),evidence,NOW,None)
        order=[]
        def retain(*args):
            order.append(args[2]);return REFERENCE
        original=self.model.commit
        def commit(actions):
            order.append('write');original(actions)
        self.model.commit=commit
        with patch.object(runner,'table_identities',return_value=self.tables), patch.object(runner.operator,'approval',return_value={'approved':True}), patch.object(runner,'retain',side_effect=retain):
            result=runner.mutate(self.selected,self.execution,'cancel-unclaimed',self.prepared.request_pk,'decision',packet,evidence,
                                 Mock(),Mock(),Mock(),'token',clock=lambda:NOW,store_factory=lambda *args:self.model)
        self.assertEqual(order,['decision','write','result'])
        self.assertEqual(result['result']['status'],'COMMITTED');self.assertTrue(result['receipt_retained'])

    def test_failed_decision_retention_prevents_write(self):
        evidence=self.evidence('cancel-unclaimed')
        packet=runner.candidate(self.selected,self.execution,'cancel-unclaimed',self.prepared.request_pk,'decision',self.tables,self.model.read(),evidence,NOW,None)
        with patch.object(runner,'table_identities',return_value=self.tables), patch.object(runner.operator,'approval',return_value={'approved':True}), patch.object(runner,'retain',side_effect=RuntimeError('storage unavailable')):
            with self.assertRaises(RuntimeError):runner.mutate(self.selected,self.execution,'cancel-unclaimed',self.prepared.request_pk,'decision',packet,evidence,
                Mock(),Mock(),Mock(),'token',clock=lambda:NOW,store_factory=lambda *args:self.model)
        self.assertFalse(self.model.calls)

    def test_failed_result_receipt_never_repeats_mutation(self):
        evidence=self.evidence('cancel-unclaimed')
        packet=runner.candidate(self.selected,self.execution,'cancel-unclaimed',self.prepared.request_pk,'decision',self.tables,self.model.read(),evidence,NOW,None)
        with patch.object(runner,'table_identities',return_value=self.tables), patch.object(runner.operator,'approval',return_value={'approved':True}), patch.object(runner,'retain',side_effect=[REFERENCE,RuntimeError('storage unavailable')]):
            result=runner.mutate(self.selected,self.execution,'cancel-unclaimed',self.prepared.request_pk,'decision',packet,evidence,
                Mock(),Mock(),Mock(),'token',clock=lambda:NOW,store_factory=lambda *args:self.model)
        self.assertFalse(result['receipt_retained']);self.assertEqual(result['result']['status'],'COMMITTED');self.assertEqual(len(self.model.calls),1)

    def test_expiry_after_retention_prevents_write(self):
        evidence=self.evidence('cancel-unclaimed')
        packet=runner.candidate(self.selected,self.execution,'cancel-unclaimed',self.prepared.request_pk,'decision',self.tables,self.model.read(),evidence,NOW,None)
        clock=Mock(side_effect=[NOW,NOW+timedelta(hours=2)])
        with patch.object(runner,'table_identities',return_value=self.tables), patch.object(runner.operator,'approval',return_value={'approved':True}), patch.object(runner,'retain',return_value=REFERENCE):
            with self.assertRaises(rm.ManifestError):runner.mutate(self.selected,self.execution,'cancel-unclaimed',self.prepared.request_pk,'decision',packet,evidence,
                Mock(),Mock(),Mock(),'token',clock=clock,store_factory=lambda *args:self.model)
        self.assertFalse(self.model.calls)

    def test_normal_completion_wins_race_without_double_release(self):
        self.accepted();self.task['lastStatus']='STOPPED';self.source['kind']='TASK_STOPPED'
        outcome=self.outcome('record-stopped');before=self.model.read()
        from completion import _completion_transaction
        normal=_completion_transaction(self.tables['ledger']['table_arn'],core.typed_item(before['request']),outcome)['TransactItems']
        self.model.before_commit=lambda model:model.commit(normal)
        self.assertEqual(self.execute('record-stopped',outcome)['status'],'REJECTED')
        self.assertEqual(self.model.read()['accounting']['occupied_slots'],0)
        self.assertEqual(self.model.read()['request']['status'],'TASK_STOPPED')

    def test_unknown_evidence_never_reclassifies_a_recorded_running_task(self):
        self.accepted()
        outcome=core.LaunchObservation(core.LaunchOutcome.REJECTED,'NO_TASK')
        self.assertEqual(self.execute('resolve-no-launch',outcome)['status'],'REJECTED')
        self.assertEqual(self.model.read()['accounting']['occupied_slots'],1)

    def test_retained_stopped_evidence_used_only_for_exact_missing_task(self):
        self.accepted();self.source.update(kind='TASK_STOPPED',task=dict(self.task,lastStatus='STOPPED'))
        evidence=self.evidence('record-stopped',{'bucket':self.target['artifacts']['bucket'],'key':'job-recovery-evidence/reports/sources/a','version_id':'v1','sha256':'a'*64})
        ecs=Mock();ecs.describe_tasks.return_value={'ResponseMetadata':{'HTTPStatusCode':200},'tasks':[],'failures':[{'arn':self.task['taskArn'],'reason':'MISSING'}]}
        with patch.object(runner,'read_source',return_value=self.source):
            result=runner.observe_source(self.selected,'record-stopped',self.model.read(),evidence,Mock(),ecs)
            self.assertEqual(result['last_status'],'STOPPED')
            ecs.describe_tasks.return_value['failures']=[]
            with self.assertRaises(rm.ManifestError):runner.observe_source(self.selected,'record-stopped',self.model.read(),evidence,Mock(),ecs)

    def test_snapshot_reader_checks_request_again_inside_transaction(self):
        ddb=Mock();ddb.meta.config.retries={'total_max_attempts':1};ddb.meta.region_name='us-east-1'
        ddb.get_item.return_value={'Item':core.typed_item(self.snapshot['request'])}
        changed=deepcopy(self.snapshot);changed['request']['status']='DISPATCHING';changed['request']['dispatch_id']='new'
        ddb.transact_get_items.return_value={'Responses':[{'Item':core.typed_item(changed[k])} for k in ('gate','accounting','environment','request','slot')]}
        with self.assertRaises(rc.StoreReadError):core.DynamoStore(ddb,self.target,self.tables).read('cancel-unclaimed',self.prepared.request_pk)
        self.assertTrue(ddb.get_item.call_args.kwargs['ConsistentRead'])

    def test_retained_accepted_task_can_be_recorded_after_ecs_eviction(self):
        self.claimed();evidence=self.evidence('record-launch',{'bucket':self.target['artifacts']['bucket'],'key':'job-recovery-evidence/reports/sources/a','version_id':'v1','sha256':'a'*64})
        ecs=Mock();ecs.describe_tasks.return_value={'ResponseMetadata':{'HTTPStatusCode':200},'tasks':[],'failures':[{'arn':self.task['taskArn'],'reason':'MISSING'}]}
        with patch.object(runner,'read_source',return_value=self.source):
            result=runner.observe_source(self.selected,'record-launch',self.model.read(),evidence,Mock(),ecs)
        self.assertEqual(result.outcome,core.LaunchOutcome.ACCEPTED)
        self.assertEqual(self.execute('record-launch',result)['status'],'COMMITTED')
        self.assertEqual(self.model.read()['accounting']['occupied_slots'],1)

    def test_missing_lookup_cannot_release_recorded_task(self):
        self.accepted();self.task['lastStatus']='STOPPED';self.source['kind']='TASK_STOPPED'
        lookup=self.model.read()['lookup'];del self.model.rows[(self.tables['ledger']['table_arn'],lookup['pk'])]
        self.assertEqual(self.execute('record-stopped',self.outcome('record-stopped'))['status'],'REJECTED')
        self.assertEqual(self.model.read()['accounting']['occupied_slots'],1)

    def test_no_launch_rejection_or_non_dispatch_requires_positive_source(self):
        self.claimed()
        rejected=dict(self.source,kind='RUN_TASK_REJECTION',response={'Error':{'Code':'AccessDeniedException'},'ResponseMetadata':{'HTTPStatusCode':403,'RetryAttempts':0,'RequestId':'aws-request'}})
        self.assertEqual(self.outcome('resolve-no-launch',rejected).outcome,core.LaunchOutcome.REJECTED)
        rejected['response']['ResponseMetadata']['RetryAttempts']=1
        with self.assertRaises(gates.Rejected):self.outcome('resolve-no-launch',rejected)
        source=dict(self.source,kind='NOT_DISPATCHED',launch_outcome='NOT_ATTEMPTED',reason='CLAIM_NOT_CONFIRMED')
        self.assertEqual(self.outcome('resolve-no-launch',source).outcome,core.LaunchOutcome.REJECTED)
        source['reason']='NO_TASK_FOUND'
        with self.assertRaises(gates.Rejected):self.outcome('resolve-no-launch',source)

    def test_workflow_is_disabled_and_uses_separate_roles(self):
        text=(ROOT/'.github/workflows/job-recovery.yml').read_text()
        self.assertIn('if: ${{ false }}',text);self.assertIn("if: ${{ false && inputs.command != 'status' }}",text)
        self.assertIn('.operator.inspection_role_arn',text);self.assertIn('.operator.role_arn',text)
        self.assertNotIn('.coordination.coordinator_role_arn',text)
        self.assertEqual(json.loads((ROOT/'.github/job-recovery/targets.json').read_text())['targets'],{})


if __name__=='__main__':unittest.main()

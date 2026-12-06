#!/usr/bin/env python3
"""Focused offline control contracts; mocks do not establish AWS authorization."""
import base64
from copy import deepcopy
from datetime import datetime, timezone, timedelta
from io import BytesIO
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

import boto3
from boto3.dynamodb.types import TypeDeserializer
from botocore.config import Config
from botocore.exceptions import ReadTimeoutError
from botocore.stub import ANY, Stubber

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT/'scripts/deployment'))
import job_admission as core
import job_admission_control as runner
import release_coordinator as rc
import release_manifest as rm
import release_operator as operator


def fixture(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), ROOT/f'scripts/tests/{name}.py')
    module = importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
    return module

art = fixture('test-broker-artifact')
old = fixture('test-release-coordinator')
ops = fixture('test-release-operator')
NOW = datetime(2026, 12, 5, 12, tzinfo=timezone.utc)
EMPTY = rc.canonical({'schema_version': 1, 'targets': {}})
EXECUTION = dict(art.EXECUTION, workflow_ref='example/platform/.github/workflows/job-admission-control.yml@refs/heads/main', job='mutate', actor_id=44)
KEY = 'arn:aws:kms:us-east-1:123456789012:key/'
POLICY = {'environment': 'reports-dev-admission', 'role_arn': 'arn:aws:iam::123456789012:role/job-admission/unit-dev-reports-job-admission',
          'gate_cmk_arn': KEY+'33333333-3333-3333-3333-333333333333', 'ledger_cmk_arn': KEY+'44444444-4444-4444-4444-444444444444', 'authorized_user_ids': [44,55]}


class Memory:
    """Records requests and models SET/Put only; DynamoDB owns condition evaluation."""
    def __init__(self):
        self.data = {'gate': None, 'accounting': None};self.calls=[];self.fail=None;self.reads=[]
    def read(self, command, identifier=None):
        self.reads.append((command, identifier))
        if command == 'close':return {'gate': deepcopy(self.data['gate'])}
        return deepcopy(self.data)
    def commit(self, actions):
        self.calls.append(deepcopy(actions))
        if self.fail:raise self.fail
        decode=TypeDeserializer().deserialize
        for action in actions:
            if 'Put' in action:
                value={k:rc._plain(decode(v)) for k,v in action['Put']['Item'].items()}
                self.data['gate' if value['record_type']=='GATE' else 'accounting']=value
            elif 'Update' in action:
                update=action['Update']; value=deepcopy(self.data['gate'])
                for assignment in update['UpdateExpression'].removeprefix('SET ').split(', '):
                    name, token=assignment.split(' = ');value[update['ExpressionAttributeNames'][name]]=rc._plain(decode(update['ExpressionAttributeValues'][token]))
                self.data['gate']=value


class ControlTests(unittest.TestCase):
    def setUp(self):
        self.initial, self.value = art.inputs()
        initial_id = rc.digest({'sequence': 1})
        self.value['catalog']['admission_generation'] = core.generation(core.scope(self.initial['application']), initial_id, initial_id)
        binding=self.value['source_release']['binding'];binding['foundation']['publication']=deepcopy(old.PUBLICATION)
        self.value['source_release'].update(operation_id=rc.operation_id(binding),binding_sha256=rc.digest(binding))
        temp=tempfile.TemporaryDirectory();self.addCleanup(temp.cleanup)
        vendor=Path(temp.name);(vendor/'synthetic.py').write_text('x = 1\n')
        package,candidate=art.ba.build(self.initial,self.value,art.EXECUTION,vendor)
        storage=art.Storage();receipt=art.ba.publish(self.initial,self.value,dict(art.EXECUTION,job='publish'),package,candidate,rc.digest(candidate),storage)
        self.target=deepcopy(self.initial['application']);self.target['broker_artifact']={'manifest':rm.json_bytes(storage.puts[1]['Body']), 'receipt':receipt}
        self.apps=rc.canonical({'schema_version':1,'targets':{'reports-dev':self.target}})
        self.registry=rc.canonical({'schema_version':1,'targets':{'reports-dev':POLICY}})
        self.coordinators=rc.canonical({self.target['coordination']['table_arn']:{'environment':'dev-coordinator','cmk_arn':KEY+'11111111-1111-1111-1111-111111111111'}})
        self.selected=self.select()
        self.tables={k:{'table_arn':v['table_arn'],'table_id':k+'-incarnation-1'} for k,v in self.selected['tables'].items()}
        self.memory=Memory();self.sequence=0
        self.ddb=Mock();self.ddb.describe_table.side_effect=self.describe
        self.ddb.scan.return_value={'Items':[]};self.storage=art.Storage()
        self.operation=self.accepted_operation()
        self.memory.data.update(environment=old.environment(),operation=self.operation)
        self.open_binding=None

    def select(self,**kwargs):
        args=dict(raw=self.registry,applications=self.apps,coordinators=self.coordinators,foundations=EMPTY,operators=EMPTY,publishers=EMPTY,identifier='reports-dev',execution=EXECUTION)
        args.update(kwargs);return runner.select_target(**args)

    def describe(self,**kwargs):
        name=next(k for k,v in self.tables.items() if v['table_arn']==kwargs['TableName'])
        return {'Table':{'TableArn':kwargs['TableName'],'TableId':self.tables[name]['table_id'],'TableStatus':'ACTIVE',
                         'SSEDescription':{'KMSMasterKeyArn':self.selected['tables'][name]['cmk_arn']}}}

    def accepted_operation(self):
        binding=deepcopy(self.value['source_release']['binding']);binding['executor'].update(run_id='456',workflow_sha='c'*40)
        identifier=rc.operation_id(binding);claim='11111111-1111-4111-8111-111111111111'
        evidence={'kind':'execution','reference':old.REFERENCE,'operation_id':identifier,'binding_sha256':rc.digest(binding),'execution_claim_id':claim,
                  'executor':binding['executor'],'execution_status':'COMPLETED','terraform_exit_code':0,'acceptance':'PASSED'}
        return {'pk':'OPERATION#'+identifier,'schema_version':1,'operation_id':identifier,'binding':binding,'binding_sha256':rc.digest(binding),
                'state':'COMPLETED','execution_claim_id':claim,'outcome':'SUCCEEDED','evidence':evidence,'created_at':'synthetic','updated_at':'synthetic'}

    def github(self,path,token):
        executor=self.operation['binding']['executor']
        if '/contents/' in path:return rc.canonical({'encoding':'base64','content':base64.b64encode(self.apps).decode()})
        if '/jobs?' in path:return rc.canonical({'total_count':2,'jobs':[{'name':name,'run_id':456,'head_sha':executor['workflow_sha'],'status':'completed','conclusion':'success'} for name in ('Apply approved saved plan','Record application release outcome')]})
        return rc.canonical({'id':456,'run_attempt':1,'event':'workflow_dispatch','head_sha':executor['workflow_sha'],
                             'path':'.github/workflows/application-release.yml','head_branch':'main','repository':{'full_name':'example/platform'},
                             'head_repository':{'full_name':'example/platform'},'status':'completed','conclusion':'success'})

    def evidence(self,command):
        gate=self.memory.data['gate']
        tables={'gate':self.tables['gate']} if command=='close' else self.tables
        assessment={'reason':'Reviewed synthetic transition.'}
        if command=='initialize-closed':assessment={'first_use':True,'history_intact':True,'writers_fenced':True,'provenance':'Independent first-use provenance.'}
        if command=='open':assessment={'deployment_operation_id':self.operation['operation_id'],'deployment_current':True,'runtime_qualified':True,'independent_fencing_established':True,'qualification_reference':old.REFERENCE}
        return {'schema_version':1,'scope':core.scope(self.target),'tables':deepcopy(tables),'command':command,'expected_gate_sha256':rc.digest(gate),
                'closure_id':gate['closure']['id'] if gate and gate['closure'] else None,'attestor_user_id':44,'valid_until':(NOW+timedelta(hours=1)).isoformat(),
                'assessment':assessment,'references':[deepcopy(old.REFERENCE)]}

    def context(self,command,**kwargs):
        self.sequence+=1
        args=dict(target=self.target,tables=({'gate':self.tables['gate']} if command=='close' else self.tables),permitted_commands=frozenset({command}),
                  expected_gate_sha256=rc.digest(self.memory.data['gate']),decision_id=rc.digest({'sequence':self.sequence}),evidence_reference=old.REFERENCE,
                  first_use_verified=command=='initialize-closed',approval_binding=self.open_binding)
        args.update(kwargs);return core.TrustedContext(**args)

    def execute(self,command,**kwargs):
        return core.Controller(self.memory,self.context(command,**kwargs),lambda _:deepcopy(old.SSM),clock=lambda:NOW.isoformat()).execute(command)

    def initialize(self):
        result=self.execute('initialize-closed');self.assertEqual(result['status'],'COMMITTED',result);return result

    def drain(self):
        self.initialize();self.assertEqual(self.execute('mark-fenced')['status'],'COMMITTED');self.assertEqual(self.execute('mark-drained')['status'],'COMMITTED')
        gate = self.memory.data['gate']
        self.operation['binding']['jobs'] = [{'scope': core.scope(self.target), 'target_id': 'reports-dev', 'policy_sha256': 'a'*64,
            'mode': 'DRAINED', 'tables': deepcopy(self.tables), 'initialization_id': gate['initialization_id'],
            'closure_id': gate['closure']['id'], 'gate_revision': gate['revision'], 'gate_sha256': rc.digest(gate), 'evidence': None}]
        self.operation['binding_sha256'] = rc.digest(self.operation['binding'])
        self.operation['evidence']['binding_sha256'] = self.operation['binding_sha256']
        self.memory.data['operation'] = self.operation
        self.open_binding=runner.deployment_binding(self.selected,self.memory.data,self.evidence('open'),'token',self.github)

    def mutate(self,command,**kwargs):
        evidence=self.evidence(command)
        tables=runner.table_identities(self.selected,self.ddb,command)
        packet=runner.candidate(self.selected,EXECUTION,command,'decision',tables,self.memory.read(command,self.operation['operation_id']),evidence,NOW,'token',self.github)
        args=dict(selected=self.selected,execution=EXECUTION,command=command,evidence_id='decision',packet=packet,evidence=evidence,dynamodb=self.ddb,s3=self.storage,
                  read_publication=lambda _:deepcopy(old.SSM),token='token',fetch=self.github,clock=lambda:NOW,store_factory=lambda *args:self.memory)
        args.update(kwargs)
        with patch.object(operator,'approval',return_value={'reviewer':{'id':55},'candidate_sha256':rc.digest(packet)}):
            return runner.mutate(**args)

    def test_keys_are_the_existing_broker_storage_keys(self):
        self.assertEqual(core.keys(self.target)['gate'],'gate:v1:'+__import__('hashlib').sha256(b'["reports","dev"]').hexdigest())
        changed=deepcopy(self.target);changed['broker_artifact']['manifest']['admission_generation']='changed'
        self.assertEqual(core.keys(changed),core.keys(self.target))

    def test_status_does_not_initialize_absent_records(self):
        result=self.execute('status');self.assertEqual(result['reason'],'UNINITIALIZED');self.assertFalse(self.memory.calls)

    def test_status_reports_invalid_history_without_mutation(self):
        self.initialize();self.memory.calls.clear()
        self.memory.data['accounting']['occupied_slots'] = -1
        result = self.execute('status')
        self.assertEqual(result['reason'], 'MISSING_OR_INVALID_ACCOUNTING')
        self.assertEqual(result['expected_gate_sha256'], rc.digest(self.memory.data['gate']))
        self.assertFalse(self.memory.calls)

    def test_open_publication_error_is_structured_without_mutation(self):
        self.drain();self.memory.calls.clear()
        reader = Mock(side_effect=rc.PublicationError('unavailable'))
        result = core.Controller(self.memory, self.context('open'), reader).execute('open')
        self.assertEqual(result['status'], 'ERROR')
        self.assertEqual(result['reason'], 'FOUNDATION_PUBLICATION_UNAVAILABLE')
        self.assertFalse(self.memory.calls)

    def test_initialize_is_atomic_closed_and_unbound(self):
        result=self.initialize();actions=self.memory.calls[-1]
        self.assertEqual(len(actions),2);self.assertTrue(all(a['Put']['ConditionExpression']=='attribute_not_exists(#pk)' for a in actions))
        self.assertEqual(self.memory.data['gate']['initialization_id'],self.memory.data['accounting']['initialization_id'])
        self.assertIsNone(self.memory.data['gate']['approval_binding']);self.assertFalse(result['execution_allowed'])

    def test_initialization_never_resets_existing_or_orphan_accounting(self):
        self.initialize();self.memory.data['accounting']['occupied_slots']=3
        for gate in (deepcopy(self.memory.data['gate']),None):
            self.memory.data['gate']=gate
            self.assertEqual(self.execute('initialize-closed')['status'],'REJECTED')
            self.assertEqual(self.memory.data['accounting']['occupied_slots'],3)

    def test_first_use_evidence_required(self):
        self.assertEqual(self.execute('initialize-closed',first_use_verified=False)['reason'],'FIRST_USE_NOT_ESTABLISHED')
        self.assertFalse(self.memory.calls)

    def test_complete_lifecycle_preserves_accounting_and_gate_key(self):
        self.drain();before=deepcopy(self.memory.data['accounting'])
        result=self.execute('open');self.assertEqual(result['status'],'COMMITTED',result)
        self.assertEqual(self.memory.data['gate']['catalog_sha256'],self.target['broker_artifact']['manifest']['catalog_sha256'])
        self.assertEqual(self.execute('close')['status'],'COMMITTED')
        self.assertEqual(self.memory.data['accounting'],before)
        self.assertEqual(self.memory.data['gate']['closure']['phase'],'CLOSED')

    def test_fence_waits_for_unresolved_launches(self):
        self.initialize();self.memory.data['accounting'].update(unresolved_launches=1,occupied_slots=2)
        self.assertEqual(self.execute('mark-fenced')['reason'],'UNRESOLVED_LAUNCHES')

    def test_fenced_running_task_remains_occupied(self):
        self.initialize();self.memory.data['accounting']['occupied_slots']=2
        self.assertEqual(self.execute('mark-fenced')['status'],'COMMITTED')
        self.assertEqual(self.execute('mark-drained')['reason'],'OCCUPIED_JOB_SLOTS')
        self.assertEqual(self.memory.data['accounting']['occupied_slots'],2)

    def test_drain_cannot_skip_fence(self):
        self.initialize();self.assertEqual(self.execute('mark-drained')['reason'],'LAUNCH_FENCE_INCOMPLETE')

    def test_open_cannot_skip_drain(self):
        self.initialize();self.open_binding=runner.deployment_binding(self.selected,self.memory.data,self.evidence('open'),'token',self.github)
        self.assertEqual(self.execute('open')['reason'],'JOB_DRAIN_INCOMPLETE')

    def test_accounting_predicates_are_in_same_transaction(self):
        self.initialize();self.execute('mark-fenced')
        actions=self.memory.calls[-1];self.assertEqual(len(actions),2)
        c=actions[1]['ConditionCheck'];self.assertIn('#pending = :zero',c['ConditionExpression']);self.assertIn('#occupied >= :zero',c['ConditionExpression'])
        self.assertNotIn('occupied_slots',[v for k,v in c['ExpressionAttributeNames'].items() if k.startswith('#f')])
        self.execute('mark-drained');self.assertIn('#occupied = :zero',self.memory.calls[-1][1]['ConditionCheck']['ConditionExpression'])

    def test_duplicate_close_preserves_closure(self):
        self.initialize();before=deepcopy(self.memory.data['gate']);count=len(self.memory.calls)
        self.assertEqual(self.execute('close')['status'],'OBSERVED');self.assertEqual(before,self.memory.data['gate']);self.assertEqual(len(self.memory.calls),count)

    def test_close_needs_neither_accounting_nor_current_publication(self):
        self.drain();self.execute('open');self.memory.data['accounting']=None;self.memory.data['environment']=None
        self.assertEqual(self.execute('close')['status'],'COMMITTED');self.assertEqual(self.memory.reads[-1][0],'close');self.assertEqual(len(self.memory.calls[-1]),1)

    def test_gate_revision_rejects_stale_approval(self):
        self.initialize();context=self.context('mark-fenced');self.memory.data['gate']['revision']+=1
        result=core.Controller(self.memory,context,lambda _:old.SSM).execute('mark-fenced')
        self.assertEqual(result['reason'],'STALE_GATE_DECISION')

    def test_accounting_initialization_and_counter_corruption_reject(self):
        self.initialize();original=deepcopy(self.memory.data['accounting'])
        for changes in [{'initialization_id':'f'*64},{'occupied_slots':-1},{'unresolved_launches':2,'occupied_slots':1},{'schema_version':True}]:
            self.memory.data['accounting']={**original,**changes}
            self.assertEqual(self.execute('mark-fenced')['reason'],'MISSING_OR_INVALID_ACCOUNTING')

    def test_table_replacement_rejects_except_ledger_does_not_block_close(self):
        self.drain();self.execute('open');self.tables['ledger']['table_id']='replaced'
        self.assertEqual(self.execute('status')['reason'],'LEDGER_INCARNATION_CHANGED')
        self.assertEqual(self.execute('close')['status'],'COMMITTED')
        self.tables['gate']['table_id']='replaced'
        self.assertEqual(self.execute('close')['reason'],'GATE_INCARNATION_CHANGED')

    def test_open_checks_release_records_atomically(self):
        self.drain();result=self.execute('open');self.assertEqual(result['status'],'COMMITTED',result)
        actions=self.memory.calls[-1];self.assertEqual(len(actions),4)
        self.assertEqual(actions[2]['ConditionCheck']['Key']['pk'],{'S':'ENVIRONMENT'})
        self.assertEqual(actions[3]['ConditionCheck']['Key']['pk'],{'S':self.operation['pk']})

    def test_open_rejects_active_release_or_changed_epoch(self):
        self.drain();before=deepcopy(self.memory.data['environment'])
        for changes in [{'active_operation_id':'d'*64},{'eligibility_epoch':99}]:
            self.memory.data['environment']={**before,**changes}
            self.assertEqual(self.execute('open')['reason'],'FOUNDATION_NOT_ELIGIBLE')

    def test_open_rejects_current_ssm_change(self):
        self.drain();changed={**old.SSM,'Version':99}
        result=core.Controller(self.memory,self.context('open'),lambda _:changed).execute('open')
        self.assertEqual(result['reason'],'FOUNDATION_NOT_ELIGIBLE')

    def test_open_rejects_changed_approved_package(self):
        self.drain();self.target['broker_artifact']['receipt']['package']['version_id']='changed'
        self.assertEqual(self.execute('open')['reason'],'APPROVED_TARGET_CHANGED')

    def test_unknown_write_acknowledgement_never_retries(self):
        self.memory.fail=rc.StoreUncertain();result=self.execute('initialize-closed')
        self.assertEqual(result['status'],'UNCERTAIN');self.assertFalse(result['execution_allowed']);self.assertEqual(len(self.memory.calls),1)

    def test_conditional_race_is_rejected(self):
        self.memory.fail=rc.StoreRejected();self.assertEqual(self.execute('initialize-closed')['reason'],'CONDITIONAL_WRITE_REJECTED');self.assertEqual(len(self.memory.calls),1)

    def test_unauthorized_command_cannot_read_or_write(self):
        result=core.Controller(self.memory,self.context('close',permitted_commands=frozenset()),lambda _:None).execute('close')
        self.assertEqual(result['reason'],'COMMAND_NOT_AUTHORIZED');self.assertFalse(self.memory.reads)

    def test_protected_selection_and_authority_separation(self):
        for changes in [{'run_attempt':2},{'workflow_sha':'a'*40},{'workflow_ref':EXECUTION['workflow_ref'].replace('job-admission-control','arbitrary')}]:
            with self.assertRaises(ValueError):self.select(execution={**EXECUTION,**changes})
        for changes in [{'environment':'reports-dev-apply'},{'environment':'dev-coordinator'},{'role_arn':POLICY['role_arn'].replace('reports','billing')},{'gate_cmk_arn':POLICY['gate_cmk_arn'].replace('123456789012','999999999999')}]:
            with self.assertRaises(ValueError):self.select(raw=rc.canonical({'schema_version':1,'targets':{'reports-dev':{**POLICY,**changes}}}))

    def test_operator_and_publisher_subjects_cannot_be_reused(self):
        for field,value in [('operators',{'environment':POLICY['environment']}),('publishers',{'publisher_environment':POLICY['environment']})]:
            with self.assertRaises(ValueError):self.select(**{field:rc.canonical({'schema_version':1,'targets':{'other':value}})})

    def test_first_use_scans_are_bounded_unfiltered_and_key_only(self):
        runner.table_identities(self.selected,self.ddb,'initialize-closed')
        self.assertEqual(self.ddb.scan.call_count,2)
        for call in self.ddb.scan.call_args_list:
            self.assertEqual({k:v for k,v in call.kwargs.items() if k!='TableName'}, {'ConsistentRead':True,'Limit':1,'ProjectionExpression':'pk','Select':'SPECIFIC_ATTRIBUTES'})

    def test_restored_nonempty_and_incomplete_history_reject(self):
        for page in [{'Items':[{'pk':{'S':'old-request'}}]},{'Items':[],'LastEvaluatedKey':{'pk':{'S':'more'}}}]:
            self.ddb.scan.return_value=page
            with self.assertRaises(ValueError):runner.table_identities(self.selected,self.ddb,'initialize-closed')
        self.ddb.scan.return_value={'Items':[]};original=self.describe
        self.ddb.describe_table.side_effect=lambda **kw:{'Table':{**original(**kw)['Table'],'RestoreSummary':{'SourceTableArn':'source'}}}
        with self.assertRaises(ValueError):runner.table_identities(self.selected,self.ddb,'initialize-closed')

    def test_wrong_table_encryption_rejects(self):
        self.ddb.describe_table.side_effect=lambda **kw:{'Table':{**self.describe(**kw)['Table'],'SSEDescription':{'KMSMasterKeyArn':'wrong'}}}
        with self.assertRaises(ValueError):runner.table_identities(self.selected,self.ddb,'status')

    def test_close_describes_gate_only(self):
        runner.table_identities(self.selected,self.ddb,'close')
        self.assertEqual(self.ddb.describe_table.call_count,1);self.assertFalse(self.ddb.scan.called)

    def test_session_reductions_fit_sts_limit_and_disable_accounting_writes(self):
        for command in core.COMMANDS:
            policy=runner.session_policy(self.selected,command,identifier=self.operation['operation_id'])
            self.assertLessEqual(len(rc.canonical(policy)),2048)
            self.assertIn('NotAction',policy['Statement'][1])
            if command!='status':
                policy=runner.session_policy(self.selected,command,mutation=True,identifier=self.operation['operation_id'])
                self.assertLessEqual(len(rc.canonical(policy)),2048)
                if command!='initialize-closed':self.assertTrue(any(s.get('Action')=='dynamodb:PutItem' and s['Effect']=='Deny' for s in policy['Statement']))

    def test_evidence_substitution_expiry_and_unqualified_open_reject(self):
        self.drain()
        for change in [{'expected_gate_sha256':'e'*64},{'attestor_user_id':55},{'scope':{}},{'valid_until':(NOW-timedelta(seconds=1)).isoformat()}]:
            with self.assertRaises(ValueError):runner.evidence_valid(self.selected,EXECUTION,'open',self.tables,self.memory.data['gate'],{**self.evidence('open'),**change},NOW)
        evidence=self.evidence('open');evidence['assessment']['runtime_qualified']=False
        with self.assertRaises(ValueError):runner.evidence_valid(self.selected,EXECUTION,'open',self.tables,self.memory.data['gate'],evidence,NOW)

    def test_success_before_package_promotion_is_not_deployment_approval(self):
        evidence=self.evidence('open');unpromoted=deepcopy(self.target);unpromoted.pop('broker_artifact')
        def fetch(path,token):
            if '/contents/' in path:return rc.canonical({'encoding':'base64','content':base64.b64encode(rc.canonical({'schema_version':1,'targets':{'reports-dev':unpromoted}})).decode()})
            return self.github(path,token)
        with self.assertRaisesRegex(ValueError,'DEPLOYED_TARGET_CHANGED'):runner.deployment_binding(self.selected,self.memory.data,evidence,'token',fetch)

    def test_incomplete_or_failed_deployment_rejects(self):
        original=deepcopy(self.operation)
        for changes in [{'state':'EXECUTION_CLAIMED'},{'outcome':'RECOVERED'}]:
            self.operation.update(changes)
            with self.assertRaises(ValueError):runner.deployment_binding(self.selected,self.memory.data,self.evidence('open'),'token',self.github)
            self.operation.clear();self.operation.update(deepcopy(original))

    def test_retention_precedes_mutation_and_receipt_failure_preserves_commit(self):
        original=self.storage.put_object
        def fail(**kwargs):
            if kwargs['Key'].endswith('/result.json'):raise OSError('synthetic')
            return original(**kwargs)
        self.storage.put_object=fail
        receipt=self.mutate('initialize-closed')
        self.assertEqual(receipt['result']['status'],'COMMITTED');self.assertFalse(receipt['receipt_retained'])
        self.assertTrue(self.storage.puts[0]['Key'].endswith('/decision.json'))

    def test_decision_retention_failure_prevents_writes(self):
        self.storage.put_object=Mock(side_effect=OSError('synthetic'))
        with self.assertRaises(OSError):self.mutate('initialize-closed')
        self.assertFalse(self.memory.calls)

    def test_expiry_during_retention_prevents_mutation(self):
        times=iter([NOW,NOW+timedelta(hours=2)])
        with self.assertRaisesRegex(ValueError,'EVIDENCE_EXPIRED'):self.mutate('initialize-closed',clock=lambda:next(times))
        self.assertFalse(self.memory.calls)

    def test_decreasing_accounting_does_not_stale_gate_approval(self):
        self.initialize();self.memory.data['accounting']['occupied_slots']=3
        evidence=self.evidence('mark-fenced');packet=runner.candidate(self.selected,EXECUTION,'mark-fenced','decision',self.tables,self.memory.data,evidence,NOW,'token',self.github)
        self.memory.data['accounting']['occupied_slots']=1
        receipt=self.mutate('mark-fenced',packet=packet,evidence=evidence)
        self.assertEqual(receipt['result']['status'],'COMMITTED');self.assertEqual(self.memory.data['accounting']['occupied_slots'],1)

    def test_stale_packet_cannot_mutate(self):
        self.initialize();packet=runner.candidate(self.selected,EXECUTION,'mark-fenced','decision',self.tables,self.memory.data,self.evidence('mark-fenced'),NOW,'token',self.github)
        self.memory.data['gate']['revision']+=1
        with self.assertRaises(ValueError):self.mutate('mark-fenced',packet=packet)

    def test_existing_approval_helper_supports_new_job_names(self):
        fixture=ops.OperatorTests();fixture.setUp()
        fixture.github.jobs=[{'id':i,'run_id':123,'head_sha':ops.EXECUTION['commit_sha'],'name':name,'status':'completed','conclusion':'success'} for i,name in enumerate(runner.JOB_NAMES.values(),10)]
        result=operator.approval(fixture.selected,ops.EXECUTION,{'synthetic':True},'token',fixture.github,job_names=runner.JOB_NAMES)
        self.assertEqual(result['reviewer']['id'],55)

    def test_sdk_atomic_request_shapes_and_no_retry(self):
        client=boto3.client('dynamodb',region_name='us-east-1',aws_access_key_id='test',aws_secret_access_key='test',config=Config(**rc.dynamodb_client_config()))
        store=core.DynamoStore(client,self.target,self.tables)
        expected={'TransactItems':[{'Get':{'TableName':self.tables[n]['table_arn'],'Key':{'pk':{'S':core.keys(self.target)[k]}}}} for n,k in [('gate','gate'),('ledger','accounting')]]}
        with Stubber(client) as stub:
            stub.add_response('transact_get_items',{'Responses':[{},{}]},expected)
            self.assertEqual(store.read('status'),{'gate':None,'accounting':None})
            self.initialize();actions=self.memory.calls[-1]
            stub.add_response('transact_write_items',old.ACK,{'TransactItems':actions,'ClientRequestToken':ANY})
            store.commit(actions)
        client=Mock();client.meta.config.retries={'total_max_attempts':2};client.meta.region_name='us-east-1'
        with self.assertRaises(ValueError):core.DynamoStore(client,self.target,self.tables)

    def test_sdk_timeout_and_cancellation_classification(self):
        client=Mock();client.meta.config.retries={'total_max_attempts':1};client.meta.region_name='us-east-1'
        store=core.DynamoStore(client,self.target,self.tables)
        client.transact_write_items.side_effect=ReadTimeoutError(endpoint_url='https://dynamodb.invalid')
        with self.assertRaises(rc.StoreUncertain):store.commit([])
        self.assertEqual(client.transact_write_items.call_count,1)
        from botocore.exceptions import ClientError
        client.transact_write_items.side_effect=ClientError({'Error':{'Code':'TransactionCanceledException'},'ResponseMetadata':{'RetryAttempts':0}},'TransactWriteItems')
        with self.assertRaises(rc.StoreRejected):store.commit([])

    def test_workflow_stays_disabled_and_session_reductions_are_wired(self):
        text=(ROOT/'.github/workflows/job-admission-control.yml').read_text()
        self.assertIn('if: ${{ false }}',text.split('\n  inspect:',1)[1])
        self.assertIn("if: ${{ false && inputs.command != 'status' }}",text)
        self.assertIn('inline-session-policy: ${{ steps.select.outputs.read_policy }}',text)
        self.assertIn('inline-session-policy: ${{ steps.select.outputs.mutation_policy }}',text)
        self.assertEqual(json.loads((ROOT/'.github/job-admission/targets.json').read_text()),{'schema_version':1,'targets':{}})


if __name__=='__main__':unittest.main()

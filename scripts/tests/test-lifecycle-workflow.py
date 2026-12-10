#!/usr/bin/env python3
"""Offline workflow, authority and saved-plan regressions. No AWS calls."""
from copy import deepcopy
from datetime import datetime, timezone, timedelta
from io import BytesIO
import importlib.util
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
from zipfile import ZipFile


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts/deployment'))
import lifecycle_workflow as workflow
import lifecycle_plan as runner
import lifecycle_records as records
import release_coordinator as rc
import release_manifest as rm
import release_operator as operator
import application_release_plan as plan


def fixture(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), ROOT / f'scripts/tests/{name}.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

old = fixture('test-release-operator')
fencing = fixture('test-job-fencing')
NOW = datetime.now(timezone.utc)


class WorkflowTests(unittest.TestCase):
    def setUp(self):
        self.old = old.OperatorTests(); self.old.setUp(); self.addCleanup(self.old.doCleanups)
        self.execution = dict(self.old.execution, workflow_ref='example/platform/.github/workflows/lifecycle.yml@refs/heads/main', job='inspect')
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        target = deepcopy(old.foundation.TARGET)
        policy = {'plan_environment': 'foundation-retire-plan', 'execution_environment': 'foundation-retire'}
        prefix = 'arn:aws:iam::123456789012:role/'
        policy.update(plan_role_arn=prefix+'foundation-retirement/unit-dev-foundation-retire-plan',
                      execution_role_arn=prefix+'foundation-retirement/unit-dev-foundation-retire',
                      upload_role_arn=prefix+'release-artifacts/unit-dev-foundation-retirement-upload',
                      download_role_arn=prefix+'release-artifacts/unit-dev-foundation-retirement-download')
        self.policy = {'foundation': policy, 'applications': {}}
        writer_arns = [target['execution'][k] for k in ('plan_role_arn', 'apply_role_arn')] + [target['artifacts']['upload_role_arn']]
        self.inventory = {'writers': [{'arn': arn, 'role_id': 'AROA'+str(i), 'kind': 'deployment', 'credential_paths': ['OIDC'], 'resources': ['owned']} for i, arn in enumerate(writer_arns)],
                          'retained_authorities': [{'arn': v, 'role_id': 'AROARETAIN'+str(i), 'purpose': 'retirement'} for i, (k,v) in enumerate(policy.items()) if k.endswith('_arn')],
                          'downstream_operations': ['review accepted operations and issued sessions']}
        self.registries = {
            'foundation-release/targets.json': {'schema_version': 1, 'targets': {'dev': target}},
            'application-release/targets.json': {'schema_version': 1, 'targets': {}},
            'application-release/coordinators.json': rm.json_bytes(old.foundation.fixtures.fixtures.COORDINATORS),
            'release-operator/targets.json': {'schema_version': 1, 'targets': {'dev': self.old.policy}},
            'job-fencing/targets.json': {'schema_version': 1, 'targets': {'dev': {'roles': {}, 'inventory': self.inventory}}},
            'job-admission/targets.json': {'schema_version': 1, 'targets': {}},
            'job-release/targets.json': {'schema_version': 1, 'targets': {}},
            'lifecycle/targets.json': {'schema_version': 1, 'targets': {'dev': self.policy}},
        }
        self.write_registries()
        self.selected = workflow.selection(self.root, 'dev', self.execution)
        self.store = rc.MemoryStore([old.core.environment()])
        self.table = {'table_arn': old.core.SCOPE['table_arn'], 'table_id': 'incarnation-1', 'restored': False}
        self.store.identity = lambda: deepcopy(self.table)
        self.s3 = fencing.Storage(target['artifacts']['kms_key_id'])
        self.support = operator.retain(self.selected, self.execution, 'source-assessment', {'reviewed': True}, self.s3)
        self.github = self.old.github
        self.github.run['path'] = '.github/workflows/lifecycle.yml'
        self.github.jobs = [{'id': i, 'run_id': 123, 'head_sha': self.execution['commit_sha'], 'name': name, 'status': 'completed', 'conclusion': 'success'}
                            for i, name in enumerate(workflow.JOB_NAMES.values(), 10)]
        self.req = self.request('begin-lifecycle')
        self.packet = self.packet_for(self.req)

    def fetch(self, path, token):
        return self.github(path.replace("/actions/runs/124", "/actions/runs/123"), token)

    def write_registries(self):
        for name, value in self.registries.items():
            p = self.root / '.github' / name; p.parent.mkdir(parents=True, exist_ok=True); p.write_bytes(rc.canonical(value))

    def request(self, command, **values):
        raw = {'LIFECYCLE_COMMAND': command, 'LIFECYCLE_EVIDENCE_ID': 'decision' if command != 'status' else ''}
        raw.update({'LIFECYCLE_'+k.upper(): v for k,v in values.items()})
        return workflow.request(raw)

    def packet_for(self, req):
        status_req = self.request('status', lifecycle_id=req['lifecycle_id'])
        status = workflow.inspect(self.selected, self.execution, status_req, None, None, self.store, self.s3, Mock(), NOW)
        assessment = {'writers_fenced': True, 'effective_quiescence_established': True,
                      'writer_inventory_sha256': rc.digest(self.selected['writer_inventory']),
                      'quiescence_assessment': 'Reviewed role incarnations, active sessions and accepted service operations.', 'applications': {}}
        value = {'schema_version': 1, 'scope': old.core.SCOPE, 'table_id': self.table['table_id'], 'request': req,
                 'snapshot_sha256': rc.digest(status['snapshot']), 'attestor_user_id': 44,
                 'valid_until': (NOW + timedelta(hours=2)).isoformat(), 'assessment': assessment, 'references': [self.support]}
        source = None if req['command'] not in workflow.STEPS else {'repository': 'example/platform', 'root': 'environments/dev', 'ref': 'refs/heads/main', 'revision': self.execution['commit_sha']}
        return workflow.inspect(self.selected, self.execution, req, source, value, self.store, self.s3, Mock(), NOW)

    def approve(self, packet, candidate=None):
        return workflow.approve(self.selected, dict(self.execution, job='approve'), packet, candidate, self.s3, 'token', self.fetch)

    def begin(self):
        approved = self.approve(self.packet)
        result = workflow.admit(self.selected, dict(self.execution, job='admit'), self.packet, approved, self.store, self.s3, Mock(), 'token', self.fetch)
        self.assertEqual(result['status'], 'COMMITTED', result)
        return result['lifecycle_id']

    def step(self):
        lid = self.begin()
        self.execution['run_id'] = '124'
        self.github.run['id'] = 124
        for job in self.github.jobs: job['run_id'] = 124
        req = self.request('destroy', lifecycle_id=lid, workload='dev', source_ref='refs/heads/main')
        packet = self.packet_for(req)
        target = self.selected['resolved']['configuration']
        files = {'plan.tfplan': b'reviewed plan', 'plan.txt': b'private plan', 'inputs.json': b'{}',
                 'backend.json': rc.canonical({k:v for k,v in target['backend'].items() if k != 'workspace'}), rm.LOCK_FILE: b'locked providers'}
        files['metadata.json'] = rc.canonical(runner.context(self.selected, packet) | {'files_sha256': {k: rm.sha256(v) for k,v in files.items()}})
        raw = old.foundation.package(files)
        key = 'foundation-retirement-plans/124/1/plan.zip'
        self.s3.objects[(target['artifacts']['bucket'], key, 'version-1')] = raw
        candidate = {'schema_version': 1, 'packet_sha256': rc.digest(packet), 'artifact': {'bucket': target['artifacts']['bucket'], 'key': key,
                     'version_id': 'version-1', 'bundle_sha256': rm.sha256(raw), 'plan_sha256': rm.sha256(files['plan.tfplan'])}}
        return packet, candidate, raw

    def test_begin_holds_environment_blocked_with_frozen_inventory(self):
        lid = self.begin()
        self.assertEqual(self.store.records['ENVIRONMENT']['active_lifecycle_id'], lid)
        self.assertEqual(self.store.records['ENVIRONMENT']['eligibility'], 'BLOCKED')
        self.assertFalse(self.store.records['LIFECYCLE#'+lid]['execution_started'])

    def test_status_does_not_write_evidence_or_records(self):
        before, writes = deepcopy(self.store.records), len(self.s3.calls)
        workflow.inspect(self.selected, self.execution, self.request('status'), None, None, self.store, self.s3, Mock(), NOW)
        self.assertEqual(self.store.records, before); self.assertEqual(len(self.s3.calls), writes)

    def test_wrong_workflow_and_reruns_rejected(self):
        for changes in ({'run_attempt': 2}, {'workflow_ref': self.execution['workflow_ref'].replace('lifecycle.yml','untrusted.yml')}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                workflow.selection(self.root, 'dev', self.execution | changes)

    def test_authorities_cannot_share_role_or_subject(self):
        for key, value in [('plan_environment', 'foundation-retire'), ('plan_role_arn', self.policy['foundation']['execution_role_arn'])]:
            with self.subTest(key=key):
                original = self.policy['foundation'][key]; self.policy['foundation'][key] = value; self.write_registries()
                with self.assertRaises(ValueError): workflow.selection(self.root,'dev',self.execution)
                self.policy['foundation'][key] = original

    def test_planners_must_be_retained_outside_fence(self):
        self.inventory['retained_authorities'] = self.inventory['retained_authorities'][1:]; self.write_registries()
        with self.assertRaises(ValueError): workflow.selection(self.root,'dev',self.execution)

    def test_restored_table_denies_inspection(self):
        self.table['restored'] = True
        with self.assertRaises(ValueError): workflow.inspect(self.selected,self.execution,self.req,None,self.packet['evidence'],self.store,self.s3,Mock(),NOW)

    def test_stale_or_false_quiescence_evidence_rejected(self):
        for change in ('expiry','snapshot','inventory','quiescence'):
            value = deepcopy(self.packet['evidence'])
            if change == 'expiry': value['valid_until'] = (NOW - timedelta(seconds=1)).isoformat()
            if change == 'snapshot': value['snapshot_sha256'] = 'a'*64
            if change == 'inventory': value['assessment']['writer_inventory_sha256'] = 'b'*64
            if change == 'quiescence': value['assessment']['effective_quiescence_established'] = False
            with self.subTest(change=change), self.assertRaises(ValueError):
                workflow.validate_evidence(self.selected,self.execution,self.req,self.packet['snapshot'],self.table,value,NOW)

    def test_exact_evidence_version_and_bytes_are_required(self):
        for ref in (dict(self.support, sha256='c'*64), dict(self.support, uri=self.support['uri'].split('?')[0]),
                    dict(self.support, uri=self.support['uri'].replace('s3://','https://'))):
            with self.subTest(ref=ref), self.assertRaises(ValueError): workflow.read_reference(self.s3,ref,self.selected['resolved']['configuration']['artifacts']['bucket'])

    def test_single_operator_is_explicit_and_admin_bypass_stays_disabled(self):
        self.github.reviews[0]['user']['id'] = 44
        with self.assertRaises(ValueError): self.approve(self.packet)
        self.selected['operator']['require_independent_operator_approval'] = False
        self.github.environment['protection_rules'][0]['prevent_self_review'] = False
        self.assertIn('reference', self.approve(self.packet))
        self.github.environment['can_admins_bypass'] = True
        with self.assertRaises(ValueError): self.approve(self.packet)

    def test_missing_inspection_job_blocks_approval(self):
        self.github.jobs = self.github.jobs[1:]
        with self.assertRaises(ValueError): self.approve(self.packet)

    def test_preapproved_snapshot_change_blocks_mutation(self):
        approved = self.approve(self.packet)
        self.store.records['ENVIRONMENT']['revision'] += 1
        with self.assertRaises(ValueError): workflow.admit(self.selected,dict(self.execution,job='admit'),self.packet,approved,self.store,self.s3,Mock(),'token',self.fetch)

    def test_destroy_claim_and_verified_result(self):
        packet,candidate,_ = self.step(); approved = self.approve(packet,candidate)
        handoff = workflow.admit(self.selected,dict(self.execution,job='admit'),packet,approved,self.store,self.s3,Mock(),'token',self.fetch)
        self.assertTrue(handoff['grant']['execution_allowed'])
        reported = {k:handoff['grant'][k] for k in ('operation_id','binding_sha256','execution_claim_id')} | {'terraform_exit_code':0,'acceptance':'PASSED'}
        result = workflow.record(self.selected,dict(self.execution,job='record'),handoff,reported,self.store,self.s3,'token',self.fetch)
        self.assertEqual(result['state'],'COMPLETED',result)
        life = self.store.records['LIFECYCLE#'+result['lifecycle_id']]
        self.assertEqual(life['foundation_result']['retirement']['disposition'],'RETIRED')

    def test_lost_executor_result_requires_recovery(self):
        packet,candidate,_ = self.step(); approved = self.approve(packet,candidate)
        handoff = workflow.admit(self.selected,dict(self.execution,job='admit'),packet,approved,self.store,self.s3,Mock(),'token',self.fetch)
        result = workflow.record(self.selected,dict(self.execution,job='record'),handoff,None,self.store,self.s3,'token',self.fetch)
        self.assertEqual(result['state'],'RECOVERY_REQUIRED',result)
        self.assertEqual(self.store.records['ENVIRONMENT']['active_operation_id'],handoff['grant']['operation_id'])

    def test_lost_record_upload_preserves_claim(self):
        packet,candidate,_ = self.step(); approved = self.approve(packet,candidate)
        handoff = workflow.admit(self.selected,dict(self.execution,job='admit'),packet,approved,self.store,self.s3,Mock(),'token',self.fetch)
        self.s3.fail = lambda _: True
        with self.assertRaises(TimeoutError): workflow.record(self.selected,dict(self.execution,job='record'),handoff,None,self.store,self.s3,'token',self.fetch)
        self.assertEqual(self.store.records['OPERATION#'+handoff['grant']['operation_id']]['state'],'EXECUTION_CLAIMED')

    def test_old_grant_cannot_authorize_new_dispatch(self):
        packet,candidate,_ = self.step(); approved = self.approve(packet,candidate)
        handoff = workflow.admit(self.selected,dict(self.execution,job='admit'),packet,approved,self.store,self.s3,Mock(),'token',self.fetch)
        with self.assertRaises(ValueError): workflow.check_grant(dict(self.execution,run_id='125'),handoff)

    def test_tampered_bundle_or_other_prefix_denied(self):
        packet,candidate,raw = self.step()
        runner.verify_bytes(self.selected,packet,candidate,raw)
        with self.assertRaises(ValueError): runner.verify_bytes(self.selected,packet,candidate,raw+b'changed')
        candidate['artifact']['key'] = 'foundation-plans/124/1/plan.zip'
        with self.assertRaises(ValueError): runner.check_candidate(self.selected,packet,candidate)

    def test_archive_paths_and_symlinks_are_rejected(self):
        packet,candidate,raw = self.step()
        files = runner.unpack(raw); files['../../outside'] = b'x'
        with self.assertRaises(ValueError): runner.unpack(old.foundation.package(files))

    def test_destroy_postcondition_requires_no_managed_resources(self):
        packet,_,_ = self.step()
        runner.posture({'values': {'root_module': {}}},self.selected,packet,final=True)
        with self.assertRaises(ValueError): runner.posture({'values': {'root_module': {'resources':[{'type':'aws_s3_bucket','values':{},'address':'remaining'}]}}},self.selected,packet,final=True)

    def test_request_has_no_retry_or_scope_override(self):
        for args in [('destroy', {'lifecycle_id':'a'*64}), ('begin-lifecycle', {'lifecycle_id':'a'*64}), ('resolve', {'lifecycle_id':'a'*64})]:
            with self.subTest(args=args), self.assertRaises(ValueError): self.request(args[0],**args[1])

    def test_application_source_can_differ_but_execution_repo_cannot(self):
        app = deepcopy(old.foundation.fixtures.TARGET)
        self.registries['application-release/targets.json']['targets']['reports-dev'] = app
        app_policy = deepcopy(self.policy['foundation'])
        prefix='arn:aws:iam::123456789012:role/'
        app_policy.update(plan_environment='reports-retire-plan',execution_environment='reports-retire',
                          plan_role_arn=prefix+'application-deployment/unit-dev-reports-retire-plan',
                          execution_role_arn=prefix+'application-deployment/unit-dev-reports-retire',
                          upload_role_arn=prefix+'release-artifacts/unit-dev-reports-retirement-upload',
                          download_role_arn=prefix+'release-artifacts/unit-dev-reports-retirement-download')
        self.policy['applications']['reports-dev'] = app_policy
        self.inventory['retained_authorities'] += [{'arn': v, 'role_id': 'AROAPP'+str(i), 'purpose': 'retirement'}
            for i,(k,v) in enumerate(app_policy.items()) if k.endswith('_arn')]
        self.registries['job-release/targets.json']['targets']['reports-dev'] = {'mode':'DRAINED'}
        self.registries['job-admission/targets.json']['targets']['reports-dev'] = {k+'_cmk_arn': app['backend']['kms_key_id'] for k in ('gate','ledger')}
        self.write_registries()
        selected = workflow.selection(self.root,'dev',self.execution)
        self.assertNotEqual(selected['applications']['reports-dev']['source']['repository'], self.execution['repository'])
        app['execution']['repository'] = 'example/application'
        app['execution']['workflow_ref'] = app['execution']['workflow_ref'].replace('example/platform/', 'example/application/')
        self.write_registries()
        with self.assertRaises(ValueError): workflow.selection(self.root,'dev',self.execution)

    def test_lost_claim_acknowledgement_never_returns_grant(self):
        packet,candidate,_ = self.step(); approved = self.approve(packet,candidate)
        commit = self.store.commit
        def lost_ack(before,after,checks=()):
            commit(before,after,checks)
            if any(v and v.get('state') == 'EXECUTION_CLAIMED' for v in after.values()):
                raise rc.StoreUncertain('synthetic lost acknowledgement')
        self.store.commit = lost_ack
        with self.assertRaises(ValueError): workflow.admit(self.selected,dict(self.execution,job='admit'),packet,approved,self.store,self.s3,Mock(),'token',self.fetch)
        self.assertIsNotNone(self.store.records['ENVIRONMENT']['active_operation_id'])

    def test_preparation_cannot_delete_or_replace_resources(self):
        packet,_,_ = self.step(); packet['request']['command'] = 'prepare'
        for actions in (['delete'],['delete','create'],['create']):
            with self.subTest(actions=actions), self.assertRaises(ValueError):
                runner.posture({'planned_values':{},'resource_changes':[{'change':{'actions':actions}}]},self.selected,packet)

    def test_retirement_planning_and_execution_use_exact_saved_plan(self):
        lid = self.begin()
        req = self.request('prepare',lifecycle_id=lid,workload='dev',source_ref='refs/heads/main')
        packet = self.packet_for(req)
        checkout = self.root/'source'; root = checkout/'environments/dev'; root.mkdir(parents=True)
        (root/'foundation-inputs.json').write_bytes(old.foundation.INPUTS)
        (root/rm.LOCK_FILE).write_bytes(b'reviewed lock')
        for name in old.foundation.runner.AUTOMATION_PACKAGES:
            dest=checkout/name; dest.parent.mkdir(parents=True,exist_ok=True); dest.write_bytes(b'exact package')
        self.enterContext(patch.object(plan,'git_head',return_value=self.execution['commit_sha']))
        self.enterContext(patch.object(plan,'git_clean',return_value=True))
        env = {key:str(self.execution[name]) for name,key in plan.IDENTITY_KEYS.items()}
        env.update(GITHUB_RUN_ATTEMPT='1',PATH=os.environ['PATH'],HOME=str(self.root),AWS_ACCESS_KEY_ID='synthetic',AWS_SECRET_ACCESS_KEY='synthetic',AWS_SESSION_TOKEN='synthetic',SOURCE_READ_TOKEN='must-not-leak',TF_VAR_override='must-not-leak',ACTIONS_ID_TOKEN_REQUEST_TOKEN='must-not-leak')
        calls=[]
        def run(argv,**kw):
            calls.append(argv)
            self.assertNotIn('SOURCE_READ_TOKEN',kw['env']); self.assertNotIn('TF_VAR_override',kw['env']); self.assertNotIn('ACTIONS_ID_TOKEN_REQUEST_TOKEN',kw['env'])
            if argv[2]=='init':
                (root/'.terraform').mkdir()
                backend={k:v for k,v in self.selected['resolved']['configuration']['backend'].items() if k!='workspace'}
                (root/'.terraform/terraform.tfstate').write_bytes(rc.canonical({'backend':{'type':'s3','config':backend}}))
            elif argv[2]=='version': kw['stdout'].write(rc.canonical({'terraform_version':self.selected['resolved']['configuration']['terraform_version']}))
            elif argv[2]=='plan': Path(next(v.split('=',1)[1] for v in argv if v.startswith('-out='))).write_bytes(b'one exact saved binary')
            elif argv[2]=='show':
                kw['stdout'].write(rc.canonical({'planned_values':{'root_module':{}},'values':{'root_module':{}}}) if '-json' in argv else b'private plan')
        work=self.root/'planning'
        runner.run_plan(self.selected,packet,checkout,work,env,run)
        raw=(work/'plan.zip').read_bytes(); files=runner.unpack(raw)
        self.assertTrue(rc.read_json(files['inputs.json'])['job_retirement_mode'])
        self.assertNotIn('apply',[v[2] for v in calls])
        target=self.selected['resolved']['configuration']; key='foundation-retirement-plans/123/1/plan.zip'
        candidate={'schema_version':1,'packet_sha256':rc.digest(packet),'artifact':{'bucket':target['artifacts']['bucket'],'key':key,'version_id':'v-saved','bundle_sha256':rm.sha256(raw),'plan_sha256':rm.sha256(files['plan.tfplan'])}}
        self.s3.objects[(target['artifacts']['bucket'],key,'v-saved')]=raw
        approved=self.approve(packet,candidate)
        handoff=workflow.admit(self.selected,dict(self.execution,job='admit'),packet,approved,self.store,self.s3,Mock(),'token',self.fetch)
        import shutil
        shutil.rmtree(root/'.terraform')
        execution_work=self.root/'execution'; execution_work.mkdir(); (execution_work/'plan.zip').write_bytes(raw)
        calls.clear()
        result=runner.run_execute(self.selected,packet,dict(self.execution,job='execute'),handoff,candidate,checkout,execution_work,env,run)
        self.assertEqual(result['acceptance'],'PASSED',result)
        self.assertNotIn('plan',[v[2] for v in calls])
        apply_commands=[v for v in calls if v[2]=='apply']
        self.assertEqual(len(apply_commands),1)
        self.assertEqual(apply_commands[0][-1],str(execution_work/'plan.tfplan'))
        self.assertNotIn('-destroy',apply_commands[0])

    def test_absence_cannot_mask_actual_resource_destruction(self):
        packet,_,_ = self.step()
        packet['evidence']['assessment']['applications'] = {'reports-dev':{'mode':'ABSENT','source_operation_id':None}}
        runner.posture({'planned_values':{}},self.selected,packet)
        with self.assertRaises(ValueError):
            runner.posture({'planned_values':{},'resource_changes':[{'change':{'actions':['delete'],'before':{'id':'existing'}}}]},self.selected,packet)

    def test_foundation_preparation_cannot_restart_serving(self):
        packet,_,_ = self.step(); packet['request']['command']='prepare'
        for resource in ({'type':'aws_ecs_service','values':{'desired_count':2}},
                         {'type':'aws_appautoscaling_target','values':{'min_capacity':2,'service_namespace':'ecs'}}):
            with self.subTest(resource=resource), self.assertRaises(ValueError):
                runner.posture({'planned_values':{'root_module':{'resources':[resource | {'address':'module.ecs.service'}]}}},self.selected,packet)

    def test_workflow_disabled_and_credentials_stay_in_separate_jobs(self):
        text = (ROOT/'.github/workflows/lifecycle.yml').read_text()
        self.assertIn('permissions: {}',text)
        sections = dict((m.group(1), m.group(2)) for m in re.finditer(r'^  ([a-z]+):\n(.*?)(?=^  [a-z]+:|\Z)', text, re.M|re.S))
        self.assertEqual(set(sections), {'resolve', *workflow.JOB_NAMES})
        for name, job in sections.items():
            if name == 'resolve': self.assertNotIn('id-token:',job)
            else: self.assertRegex(job, r'if: \$\{\{ [^\n]*false')
        for name in ('approve','admit','record','inspect'):
            self.assertNotIn('path: workload',sections[name])
            self.assertNotIn('setup-terraform',sections[name])
        self.assertIn('always() && false',sections['record'])
        for name in ('plan','execute'):
            self.assertEqual(sections[name].count('configure-aws-credentials@'),2)
            self.assertEqual(sections[name].count('role-chaining: false'),2)
        self.assertEqual(rm.json_bytes((ROOT/'.github/lifecycle/targets.json').read_bytes())['targets'],{})



if __name__ == '__main__':
    unittest.main()

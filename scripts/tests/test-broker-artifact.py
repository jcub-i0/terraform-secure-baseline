#!/usr/bin/env python3
"""Synthetic release/publication contracts; no live AWS or approval claims."""
from copy import deepcopy
from io import BytesIO
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
from zipfile import ZipFile

import boto3
from botocore.config import Config
from botocore.stub import Stubber

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0,str(ROOT/'scripts/deployment'))
import broker_artifact as ba
import job_admission as admission
import job_launchers
import lifecycle_plan
import release_coordinator as rc
import release_manifest as rm


def fixture(path):
    spec=importlib.util.spec_from_file_location(Path(path).stem.replace('-','_'),ROOT/path)
    module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
    return module

mf=fixture('scripts/tests/test-release-manifest.py')
core=fixture('scripts/tests/test-release-coordinator.py')
cf=fixture('modules/ecs_job_broker/tests/test_catalog.py')
EXECUTION=dict(mf.EXECUTION,workflow_ref='example/platform/.github/workflows/broker-artifact.yml@refs/heads/main',workflow_sha='d'*40,job='build')
POLICY={'application_target':'reports-dev','publisher_environment':'reports-dev-broker-publish',
        'publisher_role_arn':'arn:aws:iam::123456789012:role/release-artifacts/unit-dev-reports-broker-publisher'}
REGISTRY=rc.canonical({'schema_version':1,'targets':{'reports-dev':POLICY}})


def inputs():
    selected=ba.select(REGISTRY,mf.REGISTRY,'reports-dev',EXECUTION)
    target=selected['application']
    c=cf.CatalogTests();c.setUp()
    catalog=deepcopy(c.document);catalog.update(application_id='reports',environment='dev')
    binding=core.binding();binding.update(target_id='reports-dev',backend={k:target['backend'][k] for k in ('bucket','key','region','workspace')},source_revision=mf.SOURCE['revision'])
    binding['executor']['workflow_ref']=target['execution']['workflow_ref']
    binding['foundation']={'eligibility_epoch':4,'publication':mf.status(target)['publication']}
    operation={'binding':binding,'state':'COMPLETED','outcome':'SUCCEEDED','operation_id':rc.operation_id(binding),'binding_sha256':rc.digest(binding)}
    prefix='arn:aws:';regional='us-east-1:123456789012';name='unit-dev-reports'
    for key, job in catalog['jobs'].items():
        job['binding']['task_definition_arn'] = f'{prefix}ecs:{regional}:task-definition/{name}-job-{key}:17'
    runtime={'schema_version':1,'application_id':'reports','environment':'dev',
             'function_arn':f'{prefix}lambda:{regional}:function:{name}-job-broker',
             'ledger_table_arn':f'{prefix}dynamodb:{regional}:table/{name}-job-execution-ledger',
             'request_queue_arn':f'{prefix}sqs:{regional}:{name}-job-broker-requests',
             'completion_queue_arn':f'{prefix}sqs:{regional}:{name}-job-broker-completion',
             'requests':{'gate_table_arn':f'{prefix}dynamodb:{regional}:table/{name}-job-admission-gate',
                         'catalog_approvals':{'approved_cluster_arn':catalog['cluster_arn'],
                         'approved_private_subnet_ids':sorted(c.approvals['approved_private_subnet_ids']),
                         'approved_security_groups_by_job':{k:sorted(v) for k,v in c.approvals['approved_security_groups_by_job'].items()}}}}
    inventory={'jobs':{k:v['binding'] for k,v in catalog['jobs'].items()},
               'producer_roles':{f'arn:aws:iam::123456789012:role/producer-{i}':p['role_ids'][0] for i,p in enumerate(catalog['producers'])}}
    initial_id = rc.digest({'sequence': 1})
    binding['jobs'] = [{'scope': admission.scope(target), 'target_id': 'reports-dev', 'policy_sha256': 'a'*64,
        'mode': 'DRAINED', 'tables': {k: {'table_arn': runtime['requests']['gate_table_arn'] if k == 'gate' else runtime['ledger_table_arn'],
                                      'table_id': k+'-incarnation-1'} for k in ('gate', 'ledger')},
        'initialization_id': initial_id, 'closure_id': initial_id, 'gate_revision': 2, 'gate_sha256': 'b'*64, 'evidence': None}]
    catalog['admission_generation'] = admission.generation(admission.scope(target), initial_id, initial_id)
    operation['binding_sha256'] = rc.digest(binding)
    value={'schema_version':1,'source_release':operation,'inventory':inventory,'runtime':runtime,'catalog':catalog,'approval':core.REFERENCE}
    return selected,value


class Storage:
    def __init__(self):self.objects={};self.puts=[]
    def put_object(self,**kw):
        version=str(len(self.puts)+1);self.puts.append(kw)
        self.objects[(kw['Key'],version)]=kw
        return {'VersionId':version}
    def get_object(self,**kw):
        item=self.objects[(kw['Key'],kw['VersionId'])]
        return {'VersionId':kw['VersionId'],'Body':BytesIO(item['Body']),'ServerSideEncryption':'aws:kms','SSEKMSKeyId':item['SSEKMSKeyId']}


def legacy_promotion(value, package, candidate, selected, storage):
    """Reproduce an already promoted v1 artifact without adding a legacy publisher."""
    with ZipFile(BytesIO(package)) as archive:
        files = {name: archive.read(name) for name in archive.namelist()}
    files['catalog.json'] = rc.canonical(value['catalog'])
    body = ba.zip_bytes(files)
    prefix = selected['key_prefix'] + EXECUTION['run_id'] + '/1/'
    destination = selected['application']['artifacts']
    reference = ba.put_version(storage, destination, prefix+'broker.zip', body, 'application/zip')
    manifest = dict(candidate, schema_version=1, package=reference, zip_sha256=rm.sha256(body),
                    admission_generation=value['catalog']['admission_generation'])
    del manifest['build_catalog']
    receipt = {'schema_version': 1, 'execution_allowed': False, 'status': 'CANDIDATE_PUBLISHED',
               'package': reference, 'manifest': ba.put_version(
                   storage, destination, prefix+'manifest.json', rc.canonical(manifest), 'application/json')}
    return {'manifest': manifest, 'receipt': receipt}


class BrokerArtifactTests(unittest.TestCase):
    def setUp(self):
        self.selected,self.value=inputs()
        self.directory=tempfile.TemporaryDirectory();self.addCleanup(self.directory.cleanup)
        self.vendor=Path(self.directory.name);(self.vendor/'synthetic_sdk.py').write_text('VERSION = "synthetic"\n')
        self.value=ba.recipe(self.selected,rc.canonical(self.value))
        self.package,self.candidate=ba.build(self.selected,self.value,EXECUTION,self.vendor)
        self.storage=Storage()

    def publish(self,**changes):
        args={'selected':self.selected,'value':self.value,'execution':dict(EXECUTION,job='publish'),'package':self.package,
              'candidate':self.candidate,'expected_digest':rc.digest(self.candidate),'s3':self.storage}
        args.update(changes);return ba.publish(**args)

    def promote(self):
        receipt=self.publish();manifest=rm.json_bytes(self.storage.puts[1]['Body'])
        target=deepcopy(self.selected['application']);target['broker_artifact']={'receipt':receipt,'manifest':manifest}
        target['approved_launcher_task_definition_arns'] = {
            key: job['task_definition_arn'] for key, job in self.value['inventory']['jobs'].items()}
        return target

    def deployed(self,target):
        inputs={'broker_lambda_package':{k:target['broker_artifact']['receipt']['package'][k] for k in ('bucket','key','version_id')},
                'on_demand_producer_role_arns':list(self.value['inventory']['producer_roles'])}
        runtime=self.value['runtime']
        outputs={'jobs':{k:{'task_definition':{'arn':v['task_definition_arn']},'execution_role':{'arn':v['execution_role_arn']},
                            'task_role':{'arn':v['task_role_arn']},'launcher_role':{'arn':v['launcher_role_arn']}} for k,v in self.value['inventory']['jobs'].items()},
                 'scheduler':{'execution_roles':{}},'broker':{'request_queue':{'arn':runtime['request_queue_arn']},
                 'execution_ledger':{'arn':runtime['ledger_table_arn']},'completion_delivery':{'queue':{'arn':runtime['completion_queue_arn']}}},
                 'job_infrastructure':{'admission_gate':{'table_arn':runtime['requests']['gate_table_arn']}},
                 'foundation':{'security':{'lambda_kms_key_arn':'synthetic-environment-key'},
                               'ecs':{'cluster_arn':self.value['catalog']['cluster_arn']},
                               'network':{'compute_private_subnet_ids_by_az':{str(i):subnet for i,subnet in enumerate(runtime['requests']['catalog_approvals']['approved_private_subnet_ids'])}}}}
        function={'function_name':runtime['function_arn'].split(':')[-1],'s3_bucket':inputs['broker_lambda_package']['bucket'],
                  's3_key':inputs['broker_lambda_package']['key'],'s3_object_version':inputs['broker_lambda_package']['version_id'],
                  'runtime':'python3.12','handler':'broker.lambda_handler','architectures':['x86_64'],'reserved_concurrent_executions':0,
                  'kms_key_arn':'synthetic-environment-key'}
        resources=[{'type':'aws_lambda_function','values':function},
                   {'type':'aws_sqs_queue','values':{'arn':runtime['request_queue_arn']}},
                   {'type':'aws_sqs_queue','values':{'arn':runtime['completion_queue_arn']}},
                   {'type':'aws_dynamodb_table','values':{'arn':runtime['ledger_table_arn']}}]
        if 'approved_launcher_task_definition_arns' in target:
            selected = target['approved_launcher_task_definition_arns']
            inputs['approved_launcher_task_definition_arns'] = deepcopy(selected)
            outputs['launcher_task_definition_arns'] = deepcopy(selected)
            for key, binding in self.value['inventory']['jobs'].items():
                task = outputs['jobs'][key]['task_definition']
                task.update(family=task['arn'].split('/')[-1].split(':')[0],
                            execution_role_arn=binding['execution_role_arn'], task_role_arn=binding['task_role_arn'])
                policy = {'Version': '2012-10-17', 'Statement': [
                    {'Effect': 'Allow', 'Action': 'ecs:RunTask', 'Resource': selected[key],
                     'Condition': {'ArnEquals': {'ecs:cluster': self.value['catalog']['cluster_arn']}}},
                    {'Effect': 'Allow', 'Action': 'iam:PassRole',
                     'Resource': [binding['execution_role_arn'], binding['task_role_arn']],
                     'Condition': {'StringEquals': {'iam:PassedToService': 'ecs-tasks.amazonaws.com'}}},
                ]}
                resources.append({'type': 'aws_iam_role_policy', 'name': 'job_launch', 'index': key,
                                  'address': f'aws_iam_role_policy.job_launch["{key}"]',
                                  'values': {'name': key + '-job-launch', 'role': binding['launcher_role_arn'].split('/')[-1],
                                             'policy': json.dumps(policy)}})
        return ({'outputs': {k: {'value': v} for k, v in outputs.items()}, 'root_module': {'resources': resources}},
                {'inputs': inputs, 'resolved': {'configuration': target}})

    def capture_destination(self):
        target = self.selected['application']
        return {'bucket': target['artifacts']['bucket'], 'kms_key_id': target['artifacts']['kms_key_id'],
                'prefix': f"job-recovery-evidence/{target['application_id']}/captures/"}

    def test_capture_recipe_matches_registered_storage(self):
        value = deepcopy(self.value)
        value['runtime']['evidence_capture'] = self.capture_destination()
        self.assertEqual(ba.recipe(self.selected, rc.canonical(value))['runtime']['evidence_capture'], self.capture_destination())

    def test_capture_recipe_cannot_redirect_bucket_key_or_application(self):
        for field, replacement in [('bucket', 'unapproved-bucket'), ('kms_key_id', 'arn:aws:kms:us-east-1:123456789012:key/other'),
                                   ('prefix', 'job-recovery-evidence/other/captures/')]:
            value = deepcopy(self.value)
            value['runtime']['evidence_capture'] = dict(self.capture_destination(), **{field: replacement})
            with self.subTest(field=field), self.assertRaises(ValueError):
                ba.recipe(self.selected, rc.canonical(value))

    def test_planned_capture_must_match_promoted_package(self):
        target = self.promote()
        values, prepared = self.deployed(target)
        value = deepcopy(self.value)
        value['runtime']['evidence_capture'] = self.capture_destination()
        with self.assertRaises(ValueError):
            ba.check_deployment(values, prepared, value)
        values['outputs']['evidence_capture'] = {'value': self.capture_destination()}
        prepared['inputs']['evidence_capture'] = self.capture_destination()
        ba.check_deployment(values, prepared, value)

    def test_valid_recipe_keeps_independent_approvals(self):
        self.assertEqual(self.value['runtime']['requests']['catalog_approvals']['approved_cluster_arn'],self.value['catalog']['cluster_arn'])
        self.assertEqual(self.candidate['inventory'],self.value['inventory'])

    def test_exact_workflow_and_fresh_dispatch(self):
        for change in ({'run_attempt':2},{'workflow_sha':'e'*40},{'workflow_ref':EXECUTION['workflow_ref'].replace('main','feature')}):
            with self.subTest(change=change),self.assertRaises(ValueError):ba.select(REGISTRY,mf.REGISTRY,'reports-dev',dict(EXECUTION,**change))

    def test_publisher_cannot_reuse_deployment_identity(self):
        for field,value in [('publisher_environment','reports-dev-apply'),('publisher_role_arn',self.selected['application']['execution']['apply_role_arn'])]:
            registry={'schema_version':1,'targets':{'reports-dev':dict(POLICY,**{field:value})}}
            with self.subTest(field=field),self.assertRaises(ValueError):ba.select(rc.canonical(registry),mf.REGISTRY,'reports-dev',EXECUTION)

    def test_runtime_cannot_redirect_resources(self):
        for field in ('function_arn','ledger_table_arn','request_queue_arn','completion_queue_arn'):
            value=deepcopy(self.value);value['runtime'][field]+='-foreign'
            with self.subTest(field=field),self.assertRaises(ValueError):ba.recipe(self.selected,rc.canonical(value))

    def test_network_approval_does_not_follow_catalog_selection(self):
        value=deepcopy(self.value);value['catalog']['jobs']['archive']['network']['security_group_ids']=['sg-00000000000000009']
        with self.assertRaises(ValueError):ba.recipe(self.selected,rc.canonical(value))

    def test_inventory_job_or_producer_substitution(self):
        for kind in ('jobs','producer_roles'):
            value=deepcopy(self.value);value['inventory'][kind]={}
            with self.subTest(kind=kind),self.assertRaises(ValueError):ba.recipe(self.selected,rc.canonical(value))

    def test_unsuccessful_release_is_not_a_build_input(self):
        value=deepcopy(self.value);value['source_release']['outcome']='RECOVERED'
        with self.assertRaises(ValueError):ba.recipe(self.selected,rc.canonical(value))

    def test_github_source_requires_successful_apply_and_outcome(self):
        executor=self.value['source_release']['binding']['executor']
        run={'id':int(executor['run_id']),'run_attempt':1,'event':'workflow_dispatch','head_sha':executor['workflow_sha'],
             'path':'.github/workflows/application-release.yml','head_branch':'main','repository':{'full_name':executor['repository']},
             'head_repository':{'full_name':executor['repository']},'status':'completed','conclusion':'success'}
        jobs={'total_count':2,'jobs':[{'name':name,'run_id':int(executor['run_id']),'head_sha':executor['workflow_sha'],
                                    'status':'completed','conclusion':'success'} for name in ('Apply approved saved plan','Record application release outcome')]}
        fetch=lambda path,token:rc.canonical(jobs if 'jobs?' in path else run)
        ba.verify_source_release(self.value,'synthetic',fetch)
        jobs['jobs'][1]['conclusion']='failure'
        with self.assertRaises(ValueError):ba.verify_source_release(self.value,'synthetic',fetch)

    def test_same_inputs_produce_identical_zip_and_manifest(self):
        package,candidate=ba.build(self.selected,self.value,EXECUTION,self.vendor)
        self.assertEqual(package,self.package);self.assertEqual(candidate,self.candidate)
        self.assertEqual(candidate['schema_version'], 2)
        self.assertEqual(candidate['build_catalog'], self.value['catalog'])
        self.assertEqual(candidate['catalog_sha256'], rc.digest(self.value['catalog']))
        self.assertNotIn('admission_generation', candidate)

    def test_dependency_change_changes_package_digest(self):
        (self.vendor/'synthetic_sdk.py').write_text('VERSION = "changed"\n')
        package,candidate=ba.build(self.selected,self.value,EXECUTION,self.vendor)
        self.assertNotEqual(candidate['zip_sha256'],self.candidate['zip_sha256'])
        self.assertNotEqual(package,self.package)

    def test_broker_zip_keeps_trusted_runtime_but_excludes_release_catalog(self):
        with ZipFile(BytesIO(self.package)) as archive:
            self.assertEqual(archive.read('runtime.json'), rc.canonical(self.value['runtime']))
            self.assertIn('broker.py', archive.namelist())
            self.assertIn('catalog_approval.py', archive.namelist())
            self.assertNotIn('catalog.json', archive.namelist())

    def next_closure(self):
        value = deepcopy(self.value)
        operation = value['source_release']
        binding = operation['binding']
        proof = binding['jobs'][0]
        proof.update(closure_id=rc.digest({'sequence': 7}), gate_revision=6, gate_sha256='9'*64)
        value['catalog']['admission_generation'] = admission.generation(
            proof['scope'], proof['initialization_id'], proof['closure_id'])
        operation.update(operation_id=rc.operation_id(binding), binding_sha256=rc.digest(binding))
        return ba.recipe(self.selected, rc.canonical(value))

    def assert_catalog_only_change(self, value):
        self.assertNotEqual(rc.digest(value['catalog']), rc.digest(self.value['catalog']))
        self.assertEqual(value['runtime'], self.value['runtime'])
        package, candidate = ba.build(self.selected, value, EXECUTION, self.vendor)
        self.assertEqual(rm.sha256(package), rm.sha256(self.package))
        self.assertNotEqual(candidate['catalog_sha256'], self.candidate['catalog_sha256'])
        self.assertNotEqual(candidate['release_sha256'], self.candidate['release_sha256'])
        self.assertEqual(candidate['build_catalog'], value['catalog'])

    def test_new_closure_preserves_broker_package(self):
        self.assert_catalog_only_change(self.next_closure())

    def test_worker_revision_preserves_broker_package(self):
        value = deepcopy(self.value)
        for job in (value['inventory']['jobs']['report'], value['catalog']['jobs']['report']['binding']):
            job['task_definition_arn'] = job['task_definition_arn'].rsplit(':', 1)[0] + ':18'
        self.assert_catalog_only_change(ba.recipe(self.selected, rc.canonical(value)))

    def test_trusted_runtime_change_still_changes_broker_package(self):
        value = deepcopy(self.value)
        value['runtime']['evidence_capture'] = self.capture_destination()
        package, _ = ba.build(self.selected, ba.recipe(self.selected, rc.canonical(value)), EXECUTION, self.vendor)
        self.assertNotEqual(rm.sha256(package), rm.sha256(self.package))

    def test_dependency_cannot_shadow_platform_code(self):
        (self.vendor/'broker.py').write_text('raise Exception()')
        with self.assertRaises(ValueError):ba.build(self.selected,self.value,EXECUTION,self.vendor)

    def test_symlink_and_pth_inputs_rejected(self):
        for filename in ('bad.pth','symlink.py'):
            path=self.vendor/filename
            if filename.endswith('.pth'):path.write_text('import malicious')
            else:path.symlink_to(self.vendor/'synthetic_sdk.py')
            with self.subTest(filename=filename),self.assertRaises(ValueError):ba.build(self.selected,self.value,EXECUTION,self.vendor)
            path.unlink()

    def test_published_manifest_and_receipt_bind_exact_versions(self):
        receipt=self.publish();self.assertEqual(receipt['status'],'CANDIDATE_PUBLISHED');self.assertFalse(receipt['execution_allowed'])
        manifest=rm.json_bytes(self.storage.puts[1]['Body'])
        self.assertEqual(manifest['package'],receipt['package']);self.assertEqual(receipt['manifest']['sha256'],rc.digest(manifest))
        self.assertNotIn('manifest',manifest)

    def test_changed_handoff_is_rejected_before_storage(self):
        for change in ({'package':b'changed'},{'expected_digest':'0'*64},{'execution':dict(EXECUTION,job='publish',run_attempt=2)}):
            with self.subTest(change=change),self.assertRaises(ValueError):self.publish(**change)
        self.assertFalse(self.storage.puts)

    def test_publisher_rejects_mixed_layout_or_replaced_catalog_before_storage(self):
        with ZipFile(BytesIO(self.package)) as archive:
            files = {name: archive.read(name) for name in archive.namelist()}
        mixed = ba.zip_bytes(dict(files, **{'catalog.json': rc.canonical(self.value['catalog'])}))
        substituted = deepcopy(self.candidate)
        substituted['build_catalog']['jobs']['report']['binding']['task_definition_arn'] += '9'
        substituted['catalog_sha256'] = rc.digest(substituted['build_catalog'])
        for package, candidate, reason in (
            (mixed, dict(self.candidate, zip_sha256=rm.sha256(mixed)), 'PACKAGE_LAYOUT_CHANGED'),
            (self.package, substituted, 'BUILD_RECIPE_CHANGED'),
        ):
            with self.subTest(reason=reason), self.assertRaisesRegex(rm.ManifestError, reason):
                self.publish(package=package, candidate=candidate, expected_digest=rc.digest(candidate))
        self.assertFalse(self.storage.puts)

    def test_vendor_cannot_supply_catalog_or_runtime(self):
        for name in ('catalog.json', 'runtime.json'):
            path = self.vendor / name
            path.write_bytes(b'{}')
            with self.subTest(name=name), self.assertRaisesRegex(rm.ManifestError, 'PACKAGE_SOURCE_COLLISION'):
                ba.build(self.selected, self.value, EXECUTION, self.vendor)
            path.unlink()

    def test_unversioned_upload_cannot_produce_receipt(self):
        s3=Mock();s3.put_object.return_value={'VersionId':'null'}
        with self.assertRaises(ValueError):self.publish(s3=s3)
        s3.get_object.assert_not_called()

    def test_readback_mismatch_stops_before_manifest(self):
        s3=Mock();s3.put_object.return_value={'VersionId':'v1'}
        s3.get_object.return_value={'VersionId':'v1','ServerSideEncryption':'aws:kms','SSEKMSKeyId':self.selected['application']['artifacts']['kms_key_id'],'Body':BytesIO(b'wrong')}
        with self.assertRaises(ValueError):self.publish(s3=s3)
        self.assertEqual(s3.put_object.call_count,1)

    def test_partial_publication_has_no_receipt_or_retry(self):
        original=self.storage.put_object
        def failed(**kw):
            if kw['Key'].endswith('manifest.json'):raise OSError('synthetic')
            return original(**kw)
        self.storage.put_object=Mock(side_effect=failed)
        with self.assertRaises(OSError):self.publish()
        self.assertEqual(self.storage.put_object.call_count,2)
        self.assertEqual(len(self.storage.objects),1)

    def protected_plan(self, target, status, generation, source=mf.SOURCE):
        return rm.prepare_plan(
            {'id': 'reports-dev', 'configuration': target, 'sha256': rc.digest(target), 'mode': 'apply'},
            source=source, execution=mf.EXECUTION, coordinator_status=status,
            application_inputs=rc.canonical({'jobs': {k: {} for k in self.value['inventory']['jobs']},
                                             'on_demand_producer_role_arns': list(self.value['inventory']['producer_roles']),
                                             'admission_generation': generation}),
            lockfile=mf.LOCKFILE, terraform_version=target['terraform_version'])

    def test_promoted_version_materializes_protected_inputs(self):
        target = self.promote()
        status = dict(mf.status(target), jobs=self.value['source_release']['binding']['jobs'])
        prepared = self.protected_plan(target, status, self.value['catalog']['admission_generation'])
        self.assertEqual(prepared['inputs']['broker_lambda_package']['version_id'],'1')
        self.assertNotIn('build_catalog', prepared['inputs'])
        self.assertNotIn('catalog', prepared['inputs'])
        self.assertEqual(prepared['inputs'][job_launchers.SELECTION], target[job_launchers.SELECTION])

    def test_detached_target_requires_complete_job_scoped_pins(self):
        target = self.promote()
        pins = target[job_launchers.SELECTION]
        arn = pins['report']
        for label, selection in (
            ('missing', None), ('empty', {}), ('partial', {'report': arn}),
            ('retained', dict(pins, retired=arn)), ('null revision', dict(pins, report=None)),
            ('other job', dict(pins, report=pins['archive'])),
            ('other account', dict(pins, report=arn.replace('123456789012', '222222222222'))),
            ('other region', dict(pins, report=arn.replace('us-east-1', 'us-west-2'))),
            ('other app', dict(pins, report=arn.replace('reports-job', 'billing-job'))),
            ('wildcard', dict(pins, report=arn.replace(':17', ':*'))),
            ('zero', dict(pins, report=arn.replace(':17', ':0'))),
        ):
            with self.subTest(label=label), self.assertRaises(rm.ManifestError):
                rm._target(dict(target, approved_launcher_task_definition_arns=selection))
        del target[job_launchers.SELECTION]
        with self.assertRaisesRegex(rm.ManifestError, 'LAUNCHER_SELECTION_REQUIRED'):
            rm._target(target)
        with self.assertRaisesRegex(rm.ManifestError, 'INVALID_TARGET'):
            rm._target(dict(self.selected['application'], approved_launcher_task_definition_arns=pins))

    def test_protected_selection_is_scoped_to_deployment_and_the_exact_job_set(self):
        target = self.promote()
        pins = target[job_launchers.SELECTION]
        pins['report'] = pins['report'].rsplit(':', 1)[0] + ':18'
        registry = rc.canonical({'schema_version': 1, 'targets': {'reports-dev': target}})
        self.assertEqual(ba.select(REGISTRY, registry, 'reports-dev', EXECUTION), self.selected)
        for jobs in ({'report': {}}, {**dict.fromkeys(pins, {}), 'extra': {}}):
            with self.subTest(jobs=jobs), self.assertRaisesRegex(rm.ManifestError, 'LAUNCHER_JOB_COVERAGE_CHANGED'):
                job_launchers.protected_inputs(target, jobs)

    def test_promote_and_rollback_bind_the_plan_without_changing_the_package(self):
        target = self.promote()
        status = dict(mf.status(target), jobs=self.value['source_release']['binding']['jobs'])
        plans = []
        for revision in ('17', '18', '17'):
            current = deepcopy(target)
            pins = current[job_launchers.SELECTION]
            pins['report'] = pins['report'].rsplit(':', 1)[0] + ':' + revision
            prepared = self.protected_plan(current, status, self.value['catalog']['admission_generation'])
            values, _ = self.deployed(current)
            values['outputs']['jobs']['value']['report']['task_definition']['arn'] = pins['report'].rsplit(':', 1)[0] + ':18'
            ba.check_deployment(values, prepared, ba.fetch_promoted(current, self.storage), applied=True)
            self.assertEqual(prepared['inputs'][job_launchers.SELECTION], pins)
            plans.append(prepared)
        self.assertEqual(plans[0], plans[2])
        self.assertEqual(plans[0]['inputs']['broker_lambda_package'], plans[1]['inputs']['broker_lambda_package'])
        for key in ('target_sha256', 'inputs_sha256'):
            self.assertNotEqual(plans[0]['context'][key], plans[1]['context'][key])
        self.assertEqual(len(self.storage.puts), 2)

    def test_retirement_preparation_preserves_protected_pins(self):
        target = self.promote()
        selected = {'resolved': {'id': 'foundation'}, 'applications': {'reports-dev': target},
                    'retirement': {'applications': {'reports-dev': {}}}}
        packet = {'request': {'workload': 'reports-dev'}, 'source': mf.SOURCE,
                  'evidence': {'assessment': {'expected_publication': {}}}}
        checkout = Path(self.directory.name) / 'checkout'
        root = checkout / mf.SOURCE['root']
        root.mkdir(parents=True)
        path = root / lifecycle_plan.plan.INPUT_SOURCE
        source = {'jobs': {k: {} for k in target[job_launchers.SELECTION]}}
        path.write_bytes(rc.canonical(source))
        with patch.object(lifecycle_plan.plan, 'git_head', return_value=mf.SOURCE['revision']), \
                patch.object(lifecycle_plan.plan, 'git_clean', return_value=True):
            _, inputs, _ = lifecycle_plan.prepare(selected, packet, checkout)
            self.assertEqual(inputs[job_launchers.SELECTION], target[job_launchers.SELECTION])
            path.write_bytes(rc.canonical({**source, job_launchers.SELECTION: None}))
            with self.assertRaisesRegex(rm.ManifestError, 'PROTECTED_INPUT_OVERRIDE'):
                lifecycle_plan.prepare(selected, packet, checkout)

    def test_application_cannot_supply_its_own_package(self):
        target=self.selected['application']
        with self.assertRaises(ValueError):rm.prepare_plan({'id':'reports-dev','configuration':target,'sha256':rc.digest(target),'mode':'apply'},source=mf.SOURCE,
            execution=mf.EXECUTION,coordinator_status=mf.status(target),application_inputs=b'{"jobs":{},"broker_lambda_package":{}}',lockfile=mf.LOCKFILE,terraform_version=target['terraform_version'])

    def test_protected_plan_reuses_exact_package_across_routine_releases(self):
        # Planning with a fresh drained proof must not itself grant launch authority.
        target = self.promote()
        package = target['broker_artifact']['receipt']['package']
        expected = {key: package[key] for key in ('bucket', 'key', 'version_id')}
        for change, source, value in (
            ('unchanged', mf.SOURCE, self.value),
            ('source only', dict(mf.SOURCE, revision='4'*40), self.value),
            ('new closure', mf.SOURCE, self.next_closure()),
            ('source and closure', dict(mf.SOURCE, revision='5'*40), self.next_closure()),
        ):
            with self.subTest(change=change):
                status = dict(mf.status(target), jobs=value['source_release']['binding']['jobs'])
                prepared = self.protected_plan(target, status, value['catalog']['admission_generation'], source)
                self.assertEqual(prepared['inputs']['broker_lambda_package'], expected)
                self.assertEqual(prepared['jobs'], status['jobs'])
                self.assertEqual(prepared['source'], source)
                self.assertEqual(prepared['inputs']['admission_generation'], value['catalog']['admission_generation'])
        self.assertEqual(len(self.storage.puts), 2)

    def test_reuse_requires_current_generation_and_unchanged_foundation(self):
        target = self.promote()
        value = self.next_closure()
        status = dict(mf.status(target), jobs=value['source_release']['binding']['jobs'])
        generation = value['catalog']['admission_generation']
        with self.assertRaisesRegex(rm.ManifestError, 'BROKER_JOB_PROOF_CHANGED'):
            self.protected_plan(target, mf.status(target), generation)
        with self.assertRaisesRegex(rm.ManifestError, 'CLOSURE_GENERATION_CHANGED'):
            self.protected_plan(target, status, self.value['catalog']['admission_generation'])
        for changed in (dict(status, eligibility_epoch=5), dict(status, publication=dict(status['publication'], version=8))):
            with self.subTest(status=changed), self.assertRaisesRegex(rm.ManifestError, 'STALE_BROKER_APPROVAL'):
                self.protected_plan(target, changed, generation)

    def test_reuse_rejects_changed_authority_or_replayed_proof(self):
        target = self.promote()
        original = self.value['source_release']['binding']['jobs'][0]
        later = self.next_closure()['source_release']['binding']['jobs'][0]
        cases = {
            'target': dict(later, target_id='some-other-target'),
            'policy': dict(later, policy_sha256='7'*64),
            'initialization': dict(later, initialization_id='8'*64),
            'earlier revision': dict(later, gate_revision=original['gate_revision'] - 1),
            'different gate under same closure': dict(original, gate_sha256='9'*64),
        }
        for table in ('gate', 'ledger'):
            cases[table] = deepcopy(later)
            cases[table]['tables'][table]['table_id'] = 'replacement'
        for change, proof in cases.items():
            generation = admission.generation(proof['scope'], proof['initialization_id'], proof['closure_id'])
            with self.subTest(change=change), self.assertRaisesRegex(rm.ManifestError, 'BROKER_JOB_PROOF_CHANGED'):
                self.protected_plan(target, dict(mf.status(target), jobs=[proof]), generation)

    def test_legacy_package_keeps_exact_foundation_source_and_generation(self):
        promotion = legacy_promotion(self.value, self.package, self.candidate, self.selected, self.storage)
        target = dict(self.selected['application'], broker_artifact=promotion)
        foundation=self.value['source_release']['binding']['foundation'];generation=self.value['catalog']['admission_generation']
        self.assertEqual(ba.fetch_promoted(target, self.storage), self.value)
        self.assertEqual(ba.promoted_inputs(target, mf.SOURCE, foundation, generation)['version_id'], '1')
        for source,found,gen in ((dict(mf.SOURCE,revision='f'*40),foundation,generation),(mf.SOURCE,dict(foundation,eligibility_epoch=5),generation),(mf.SOURCE,foundation,'next')):
            with self.subTest(source=source,found=found,gen=gen),self.assertRaises(ValueError):ba.promoted_inputs(target,source,found,gen)

    def test_foreign_version_or_manifest_binding_rejected(self):
        target=self.promote()
        for kind in ('package','manifest'):
            changed=deepcopy(target);changed['broker_artifact']['receipt'][kind]['key']='plans/other/file'
            with self.subTest(kind=kind),self.assertRaises(ValueError):ba.validate_promotion(changed)

    def test_apply_fetch_checks_version_encryption_hash_and_contents(self):
        target=self.promote();value=ba.fetch_promoted(target,self.storage);self.assertEqual(value,self.value)
        self.storage.objects[(target['broker_artifact']['receipt']['package']['key'],'1')]['Body']=b'corrupt'
        with self.assertRaises(ValueError):ba.fetch_promoted(target,self.storage)

    def test_apply_rechecks_detached_evidence_even_when_manifest_receipt_matches(self):
        target = self.promote()
        for change in ('missing', 'substitution', 'rehashed', 'mixed', 'unknown format'):
            changed = deepcopy(target)
            promotion = changed['broker_artifact']
            manifest = promotion['manifest']
            if change == 'missing':
                del manifest['build_catalog']
            elif change == 'mixed':
                manifest['admission_generation'] = self.value['catalog']['admission_generation']
            elif change == 'unknown format':
                manifest['schema_version'] = 3
            else:
                manifest['build_catalog']['jobs']['archive']['binding']['task_definition_arn'] += '9'
                if change == 'rehashed':
                    manifest['catalog_sha256'] = rc.digest(manifest['build_catalog'])
            promotion['receipt']['manifest']['sha256'] = rc.digest(manifest)
            with self.subTest(change=change), self.assertRaises(rm.ManifestError):
                ba.fetch_promoted(changed, self.storage)

    def test_apply_does_not_accept_zip_under_wrong_format(self):
        target = self.promote()
        del target['approved_launcher_task_definition_arns']
        promotion = target['broker_artifact']
        manifest = promotion['manifest']
        manifest['schema_version'] = 1
        manifest['admission_generation'] = manifest.pop('build_catalog')['admission_generation']
        promotion['receipt']['manifest']['sha256'] = rc.digest(manifest)
        with self.assertRaisesRegex(rm.ManifestError, 'PACKAGE_LAYOUT_CHANGED'):
            ba.fetch_promoted(target, self.storage)

    def test_legacy_registration_and_network_must_still_match(self):
        promotion = legacy_promotion(self.value, self.package, self.candidate, self.selected, self.storage)
        target = dict(self.selected['application'], broker_artifact=promotion)
        values,prepared=self.deployed(target);ba.check_deployment(values,prepared,self.value)
        with self.assertRaisesRegex(rm.ManifestError, 'INVALID_LEGACY_PROMOTION'):
            ba.validate_promotion(dict(target, approved_launcher_task_definition_arns={}))
        values['outputs']['jobs']['value']['archive']['task_definition']['arn']+='9'
        with self.assertRaises(ValueError):ba.check_deployment(values,prepared,self.value)
        values,prepared=self.deployed(target)
        values['outputs']['foundation']['value']['ecs']['cluster_arn']+='-changed'
        with self.assertRaises(ValueError):ba.check_deployment(values,prepared,self.value)

    def test_new_lambda_can_leave_aggregate_broker_output_unknown(self):
        target=self.promote();values,prepared=self.deployed(target)
        values['outputs']['broker']={'sensitive':False}
        ba.check_deployment(values,prepared,self.value)
        values['root_module']['resources'][1]['values'].pop('arn')
        with self.assertRaises(ValueError):ba.check_deployment(values,prepared,self.value)

    def selected_launchers(self):
        values, prepared = self.deployed(self.promote())
        selected = values['outputs']['launcher_task_definition_arns']['value']
        return values, prepared, selected

    def launcher_creation(self):
        values, prepared, selected = self.selected_launchers()
        grant = next(r for r in values['root_module']['resources'] if r.get('index') == 'report')
        change = {'address': grant['address'], 'type': grant['type'], 'mode': 'managed',
                  'change': {'actions': ['create'], 'before': None, 'after': deepcopy(grant['values'])}}
        output = {'actions': ['create'], 'before': None, 'after': deepcopy(selected), 'after_unknown': False}
        return values, prepared, {'resource_changes': [change], 'output_changes': {job_launchers.OUTPUT: output}}

    def test_launcher_creation_and_unchanged_registration_remain_ordinary(self):
        values, prepared, reviewed = self.launcher_creation()
        change = reviewed['resource_changes'][0]['change']
        output = reviewed['output_changes'][job_launchers.OUTPUT]
        reviewed['resource_drift'] = [{'mode': 'managed', 'address': 'aws_iam_role_policy.unrelated',
                                       'change': {'actions': ['delete']}}]
        for action in ('create', 'no-op'):
            if action == 'no-op':
                for item in (change, output):
                    item.update(actions=[action], before=deepcopy(item['after']))
            with self.subTest(action=action):
                self.assertIsNone(job_launchers.verify(values, prepared, **reviewed))
                self.assertIsNone(ba.check_deployment(values, prepared, self.value, **reviewed))
                self.assertIsNone(ba.check_deployment(values, prepared, self.value, applied=True, **reviewed))

    def test_launcher_recreation_requires_recovery_before_plan_and_apply(self):
        values, prepared, initial = self.launcher_creation()
        grant = initial['resource_changes'][0]
        policy = grant['change']['after']
        deleted = dict(grant, change={'actions': ['delete'], 'before': policy, 'after': None})
        # Refresh can also expose the old grant on the launcher role itself.
        role = {'name': policy['role'], 'inline_policy': [{k: policy[k] for k in ('name', 'policy')}]}
        removed = {'address': 'aws_iam_role.launcher["report"]', 'type': 'aws_iam_role', 'mode': 'managed',
                   'change': {'actions': ['update'], 'before': role, 'after': dict(role, inline_policy=[])}}
        output = initial['output_changes'][job_launchers.OUTPUT]
        pinned = {job_launchers.OUTPUT: dict(output, actions=['no-op'], before=output['after'])}
        cases = {
            'unchanged pin and deletion': dict(output_changes=pinned, resource_drift=[removed, deleted]),
            'prior pin alone': dict(output_changes=pinned),
            'deletion alone': dict(resource_drift=[deleted]),
            'previous address': dict(resource_drift=[dict(deleted, address='aws_iam_role_policy.old')]),
            'role mirror alone': dict(resource_drift=[removed]),
            'prior grant': dict(resource_changes=[dict(grant, change=dict(grant['change'], before=policy))]),
            'missing output': dict(output_changes={}),
            'unknown selection': dict(output_changes={job_launchers.OUTPUT: dict(output, after_unknown=True)}),
        }
        for evidence, overrides in cases.items():
            reviewed = {**initial, **overrides}
            with self.subTest(evidence=evidence, stage='plan'), self.assertRaisesRegex(
                    rm.ManifestError, 'LAUNCHER_POLICY_RECOVERY_REQUIRED'):
                job_launchers.verify(values, prepared, **reviewed)
            for applied in (False, True):
                with self.subTest(evidence=evidence, applied=applied), self.assertRaisesRegex(
                        rm.ManifestError, 'LAUNCHER_POLICY_RECOVERY_REQUIRED'):
                    ba.check_deployment(values, prepared, self.value, applied=applied, **reviewed)

    def test_registration_can_advance_while_launcher_holds_approved_revision(self):
        values, prepared, selected = self.selected_launchers()
        task = values['outputs']['jobs']['value']['report']['task_definition']
        for arn in (None, selected['report'].rsplit(':', 1)[0] + ':18'):
            with self.subTest(registered=arn):
                task['arn'] = arn
                self.assertNotEqual(task['arn'], selected['report'])
                changes = {'jobs': {'after_unknown': {'report': {'task_definition': {'arn': arn is None}}}}}
                ba.check_deployment(values, prepared, self.value, output_changes=changes)

    def test_approved_selection_cannot_mask_role_substitution(self):
        values, prepared, _ = self.selected_launchers()
        for role in ('launcher_role', 'execution_role', 'task_role'):
            changed = deepcopy(values)
            changed['outputs']['jobs']['value']['report'][role]['arn'] += '-changed'
            with self.subTest(role=role), self.assertRaises(rm.ManifestError):
                ba.check_deployment(changed, prepared, self.value)

    def test_partial_plan_must_retain_known_roles_and_resolve_registration_after_apply(self):
        values, prepared, _ = self.selected_launchers()
        jobs = values['outputs']['jobs'].pop('value')
        task = jobs['report']['task_definition']
        del task['arn']
        changes = {'jobs': {'after': jobs, 'after_unknown': {'report': {'task_definition': {'arn': True}}}}}
        ba.check_deployment(values, prepared, self.value, output_changes=changes)
        with self.assertRaisesRegex(rm.ManifestError, 'REGISTERED_JOB_REVISION_UNKNOWN'):
            ba.check_deployment(values, prepared, self.value, output_changes={'jobs': {'after': jobs}})
        with self.assertRaises(rm.ManifestError):
            ba.check_deployment(values, prepared, self.value, output_changes=changes, applied=True)
        del jobs['report']['launcher_role']['arn']
        with self.assertRaises(rm.ManifestError):
            ba.check_deployment(values, prepared, self.value, output_changes=changes)

    def test_registered_identity_must_resolve_within_the_same_family_and_roles(self):
        values, prepared, selected = self.selected_launchers()
        for field, change in (('arn', None), ('arn', selected['archive']), ('arn', selected['report'] + ':*'),
                              ('family', 'other'), ('task_role_arn', 'other'), ('execution_role_arn', 'other')):
            changed = deepcopy(values)
            changed['outputs']['jobs']['value']['report']['task_definition'][field] = change
            with self.subTest(field=field, change=change), self.assertRaises(rm.ManifestError):
                ba.check_deployment(changed, prepared, self.value, applied=True)

    def test_protected_selection_never_falls_back_to_registered_task(self):
        values, prepared, _ = self.selected_launchers()
        for container, key in ((values['outputs'], 'launcher_task_definition_arns'),
                               (prepared['inputs'], job_launchers.SELECTION)):
            saved = container.pop(key)
            with self.subTest(key=key), self.assertRaisesRegex(rm.ManifestError, 'LAUNCHER_SELECTION_CHANGED'):
                ba.check_deployment(values, prepared, self.value)
            container[key] = saved

    def test_correct_output_cannot_hide_unknown_or_broadened_launcher_policy(self):
        values, prepared, _ = self.selected_launchers()
        resources = values['root_module']['resources']
        launcher = resources[-1]['values']
        original = json.loads(launcher['policy'])
        for index, updates in (
            (0, {'Resource': '*'}), (0, {'Action': ['ecs:RunTask', 'ecs:StopTask']}),
            (0, {'Condition': {}}), (1, {'Resource': '*'}), (1, {'Condition': {}}),
            (1, {'NotResource': '*'}),
        ):
            changed = deepcopy(original)
            changed['Statement'][index].update(updates)
            launcher['policy'] = json.dumps(changed)
            with self.subTest(change=updates, index=index), self.assertRaisesRegex(rm.ManifestError, 'LAUNCHER_POLICY_CHANGED'):
                ba.check_deployment(values, prepared, self.value)
        launcher['policy'] = None
        with self.assertRaisesRegex(rm.ManifestError, 'LAUNCHER_POLICY_UNKNOWN'):
            ba.check_deployment(values, prepared, self.value)
        launcher.update(role='other-role', policy=json.dumps(original))
        with self.assertRaisesRegex(rm.ManifestError, 'LAUNCHER_POLICY_COVERAGE_CHANGED'):
            ba.check_deployment(values, prepared, self.value)
        resources.pop()
        with self.assertRaisesRegex(rm.ManifestError, 'LAUNCHER_POLICY_COVERAGE_CHANGED'):
            ba.check_deployment(values, prepared, self.value)

    def test_second_inline_grant_on_an_approved_launcher_is_rejected(self):
        values, prepared, _ = self.selected_launchers()
        resources = values['root_module']['resources']
        resources.append(dict(resources[-1], name='another_policy'))
        with self.assertRaisesRegex(rm.ManifestError, 'LAUNCHER_POLICY_COVERAGE_CHANGED'):
            ba.check_deployment(values, prepared, self.value)

    def test_launcher_policy_targets_must_resolve_and_match_without_case_aliases(self):
        values, prepared, _ = self.selected_launchers()
        resources = values['root_module']['resources']
        policy = resources[-1]['values']
        role = policy['role']
        policy['role'] = role.upper()
        ba.check_deployment(values, prepared, self.value)
        other = {'name': 'second', 'policy': policy['policy']}
        resources.append({'type': 'aws_iam_role_policy', 'values': other})
        for target in (None, '', role, role.upper()):
            with self.subTest(target=target), self.assertRaises(rm.ManifestError):
                if target is not None:
                    other['role'] = target
                ba.check_deployment(values, prepared, self.value)
        other['role'] = 'unrelated-role'
        ba.check_deployment(values, prepared, self.value)

    def test_role_inline_policy_must_be_the_same_named_grant(self):
        values, prepared, _ = self.selected_launchers()
        resources = values['root_module']['resources']
        policy = resources[-1]['values']
        mirror = {k: policy[k] for k in ('name', 'policy')}
        role = {'name': policy['role'].upper()}
        resources.append({'type': 'aws_iam_role', 'values': role})
        for applied in (False, True):
            role['inline_policy'] = [dict(mirror, policy=json.dumps(json.loads(mirror['policy']), indent=2))]
            ba.check_deployment(values, prepared, self.value, applied=applied)
            for entries in ([dict(mirror, name='extra')], [mirror, mirror], [dict(mirror, policy=None)],
                            [dict(mirror, policy=mirror['policy'].replace(':17"', ':18"'))]):
                role['inline_policy'] = entries
                with self.subTest(entries=entries, applied=applied), self.assertRaises(rm.ManifestError):
                    ba.check_deployment(values, prepared, self.value, applied=applied)
        role.pop('name')
        with self.assertRaises(rm.ManifestError):
            ba.check_deployment(values, prepared, self.value)
        role['name'] = 'unrelated-role'
        ba.check_deployment(values, prepared, self.value)

    def test_only_a_proven_pre_update_mirror_survives_promotion_and_rollback(self):
        values, prepared, selected = self.selected_launchers()
        resources = values['root_module']['resources']
        grant = resources[-1]
        policy = grant['values']
        mirror = {'name': policy['name'], 'policy': policy['policy'].replace(':17"', ':18"')}
        target = prepared['resolved']['configuration']
        boundary = 'arn:aws:iam::123456789012:policy/application-runtime/report-launcher-boundary'
        target['runtime_permissions_boundary_arns'][policy['role']] = boundary
        prior = deepcopy(selected)
        prior[grant['index']] = prior[grant['index']].replace(':17', ':18')
        outputs = {'launcher_task_definition_arns': {'actions': ['update'], 'before': prior, 'after': selected}}
        role = {'name': policy['role'], 'inline_policy': [mirror], 'unique_id': 'AROA10000000000000000',
                'arn': self.value['inventory']['jobs'][grant['index']]['launcher_role_arn'],
                'permissions_boundary': boundary, 'managed_policy_arns': [],
                'assume_role_policy': json.dumps({'Version': '2012-10-17', 'Statement': [{
                    'Effect': 'Allow', 'Action': 'sts:AssumeRole', 'Principal': {
                        'AWS': 'arn:aws:iam::123456789012:role/unit-dev-reports-job-broker-execution'}}]})}
        resources.append({'type': 'aws_iam_role', 'address': 'aws_iam_role.launcher', 'values': role})
        role_change = {'address': 'aws_iam_role.launcher', 'type': 'aws_iam_role',
                       'change': {'actions': ['no-op'], 'before': deepcopy(role), 'after': deepcopy(role)}}
        change = {'address': grant['address'], 'type': grant['type'],
                  'change': {'actions': ['update'], 'before': dict(policy, **mirror), 'after': deepcopy(policy)}}
        for applied in (False, True):
            for evidence in ([], [change], [role_change], [role_change, dict(change, address='other')]):
                with self.subTest(applied=applied, evidence=len(evidence)), self.assertRaises(rm.ManifestError):
                    ba.check_deployment(values, prepared, self.value, output_changes=outputs, resource_changes=evidence, applied=applied)
            promotion = ba.check_deployment(values, prepared, self.value, output_changes=outputs,
                                            resource_changes=[role_change, change], applied=applied)
            if applied:
                self.assertIsNone(promotion)
            else:
                self.assertEqual(promotion.address, grant['address'])
        change['change']['before']['policy'] = policy['policy']
        with self.assertRaises(rm.ManifestError):
            ba.check_deployment(values, prepared, self.value, output_changes=outputs, resource_changes=[role_change, change])

    def test_unresolved_embedded_policy_cannot_disappear_from_planned_values(self):
        values, prepared, _ = self.selected_launchers()
        resources = values['root_module']['resources']
        policy = resources[-1]['values']
        role = {'name': policy['role']}
        resources.append({'type': 'aws_iam_role', 'address': 'aws_iam_role.launcher', 'values': role})
        unknown = {}
        changes = [{'type': 'aws_iam_role', 'address': 'aws_iam_role.launcher', 'change': {'after_unknown': unknown}}]
        for mask in (True, [{'policy': True}], [{'name': True}]):
            unknown['inline_policy'] = mask
            with self.subTest(mask=mask), self.assertRaisesRegex(rm.ManifestError, 'LAUNCHER_POLICY_UNKNOWN'):
                ba.check_deployment(values, prepared, self.value, resource_changes=changes)
        role['inline_policy'] = [{k: policy[k] for k in ('name', 'policy')}]
        unknown['inline_policy'] = [{}]
        ba.check_deployment(values, prepared, self.value, resource_changes=changes)

    def test_matching_registration_cannot_mask_changed_or_incomplete_launcher_selection(self):
        values, prepared, selected = self.selected_launchers()
        ba.check_deployment(values, prepared, self.value)
        for change, selection in (
            ('unapproved revision', dict(selected, report=selected['report'].rsplit(':', 1)[0] + ':18')),
            ('partial selection', {'archive': selected['archive']}),
            ('unknown selection', None),
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                values['outputs']['launcher_task_definition_arns'] = {'value': selection}
                ba.check_deployment(values, prepared, self.value)

    def test_unknown_or_changed_producers_block_deployment(self):
        target=self.promote();values,prepared=self.deployed(target)
        values['outputs']['scheduler']['value']['execution_roles']={'nightly':{'arn':next(iter(self.value['inventory']['producer_roles'])),'unique_id':None}}
        with self.assertRaises(ValueError):ba.check_deployment(values,prepared,self.value)

    def test_enablement_and_package_substitution_rejected(self):
        target=self.promote()
        for field,value in (('reserved_concurrent_executions',1),('s3_object_version','other'),('handler','other.handler'),('kms_key_arn','wrong')):
            values,prepared=self.deployed(target);values['root_module']['resources'][0]['values'][field]=value
            with self.subTest(field=field),self.assertRaises(ValueError):ba.check_deployment(values,prepared,self.value)

    def test_sdk_publication_uses_versioned_encrypted_requests(self):
        client=boto3.client('s3',region_name='us-east-1',aws_access_key_id='test',aws_secret_access_key='test',config=Config(retries={'total_max_attempts':1}))
        storage=self.selected['application']['artifacts'];body=b'synthetic'
        with Stubber(client) as stub:
            stub.add_response('put_object',{'VersionId':'v1'},{'Bucket':storage['bucket'],'Key':'broker-artifacts/reports/test/broker.zip','Body':body,'ContentType':'application/zip','ServerSideEncryption':'aws:kms','SSEKMSKeyId':storage['kms_key_id'],'BucketKeyEnabled':True})
            stub.add_response('get_object',{'VersionId':'v1','Body':BytesIO(body),'ServerSideEncryption':'aws:kms','SSEKMSKeyId':storage['kms_key_id']},{'Bucket':storage['bucket'],'Key':'broker-artifacts/reports/test/broker.zip','VersionId':'v1'})
            reference=ba.put_version(client,storage,'broker-artifacts/reports/test/broker.zip',body,'application/zip')
        self.assertEqual(reference['sha256'],rm.sha256(body))

    def test_sdk_lock_matches_runtime_pins(self):
        def pins(path):
            return {line.split()[0].replace('_','-').lower() for line in path.read_text().splitlines() if line.strip() and not line.startswith('#')}
        directory=ROOT/'modules/ecs_job_broker/lambda'
        self.assertEqual(pins(directory/'requirements-sdk.txt'),pins(directory/'requirements-sdk.lock'))
        self.assertTrue(all('--hash=sha256:' in line for line in (directory/'requirements-sdk.lock').read_text().splitlines() if line.strip() and not line.startswith('#')))

    def test_disabled_workflow_and_empty_registry(self):
        text=(ROOT/'.github/workflows/broker-artifact.yml').read_text()
        self.assertIn('if: ${{ false }}',text.split('\n  publish:',1)[1])
        self.assertNotIn('id-token: write',text.split('\n  build:',1)[1].split('\n  publish:',1)[0])
        self.assertIn('artifact-ids: ${{ needs.build.outputs.artifact_id }}',text)
        self.assertNotIn('terraform apply',text)
        self.assertEqual(json.loads((ROOT/'.github/broker-artifacts/targets.json').read_text()),{'schema_version':1,'targets':{}})


if __name__ == '__main__':unittest.main()

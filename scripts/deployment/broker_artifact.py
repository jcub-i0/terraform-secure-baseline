#!/usr/bin/env python3
"""Protected broker candidates. Publication is not promotion or activation.

The reviewed release file is an administrator attestation of a successful
application release and its narrow resource inventory. GitHub evidence checks
its run/jobs; it does not establish live AWS drift, network rules or fencing.
"""

import argparse
from copy import deepcopy
from io import BytesIO
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from zipfile import ZipFile, ZipInfo, ZIP_DEFLATED

import application_release_plan as plan
import application_release_apply as apply
import job_launchers
import release_manifest as rm
import release_coordinator as rc

ROOT = Path(__file__).resolve().parents[2]
LAMBDA = ROOT / 'modules/ecs_job_broker/lambda'
sys.path.insert(0, str(LAMBDA))
from catalog import load_catalog

MAX_PACKAGE = 128 * 1024 * 1024  # Local memory/decompression guard, not a service quota.
CONFIG_ROOT = '.github/broker-artifacts'


def exact_file(root, relative):
    parts = rm.relative_path(relative).parts
    path = Path(root)
    for part in parts:
        path /= part
        rm.require(not path.is_symlink(), 'SYMLINK_INPUT')
    return plan.regular_bytes(path)


def select(raw, applications, identifier, execution):
    registry = rm.json_bytes(raw)
    rm.fields(registry, 'schema_version targets', 'INVALID_REGISTRY')
    rm.require(type(registry['schema_version']) is int and registry['schema_version'] == 1, 'INVALID_REGISTRY')
    policy = registry['targets'][identifier]
    rm.fields(policy, 'application_target publisher_environment publisher_role_arn', 'INVALID_PUBLISHER')
    resolved = rm.resolve_target(applications, origin={'repository': execution['repository'], 'revision': execution['commit_sha']},
                                 target_id=policy['application_target'], mode='apply')
    target = resolved['configuration']
    # A promoted version is a consumer selection, not publisher authority.
    application = deepcopy(target)
    application.pop('broker_artifact', None)
    application.pop(job_launchers.SELECTION, None)
    ref = target['execution']['workflow_ref'].split('@', 1)[1]
    rm.require(execution['run_attempt'] == 1 and execution['repository'] == target['execution']['repository']
               and execution['workflow_ref'] == f"{execution['repository']}/.github/workflows/broker-artifact.yml@{ref}"
               and execution['ref'] == ref and execution['workflow_sha'] == execution['commit_sha'], 'PUBLISHER_WORKFLOW_CHANGED')
    forbidden = {target['execution'][k].lower() for k in ('plan_environment', 'apply_environment')}
    prefix = f"arn:{target['coordination']['table_arn'].split(':')[1]}:iam::{target['account_id']}:role/release-artifacts/"
    expected = f"{prefix}{target['cloud_name']}-{target['environment']}-{target['application_id']}-broker-publisher"
    rm.require(rc.text(policy['publisher_environment']) and not any(c in policy['publisher_environment'] for c in '*?')
               and policy['publisher_environment'].lower() not in forbidden and policy['publisher_role_arn'] == expected,
               'PUBLISHER_AUTHORITY_CHANGED')
    return {'id': identifier, 'application_target': policy['application_target'], 'application': application,
            'publisher': deepcopy(policy), 'key_prefix': f"broker-artifacts/{target['application_id']}/"}


def _source_proof(target, target_id, operation, catalog):
    """The build inventory must come from an accepted, drained deployment."""
    from job_admission import scope as job_scope, generation

    binding = operation['binding']
    context = rc.TrustedContext(rm.scope(target), target['coordination']['parameter_name'], frozenset({'status'}))
    controller = rc.Coordinator(rc.MemoryStore(), context, lambda _: None)
    controller._binding(binding)
    # Validated source evidence is protected review input, never a dispatch body.
    rm.require(operation['state'] == 'COMPLETED' and operation['outcome'] == 'SUCCEEDED'
               and operation['operation_id'] == rc.operation_id(binding) and operation['binding_sha256'] == rc.digest(binding)
               and binding['kind'] == 'application' and binding['mode'] == 'apply'
               and binding['target_id'] == target_id
               and binding['backend'] == {k: target['backend'][k] for k in ('bucket','key','region','workspace')}
               and binding['executor']['workflow_ref'] == target['execution']['workflow_ref']
               and binding['executor']['repository'] == target['execution']['repository']
               and binding['executor']['job'] == 'apply' and binding['executor']['run_attempt'] == 1,
               'SOURCE_RELEASE_NOT_ACCEPTED')
    proofs = [proof for proof in binding.get('jobs', []) if proof['scope'] == job_scope(target)]
    rm.require(binding['schema_version'] == 2 and len(proofs) == 1 and proofs[0]['mode'] == 'DRAINED'
               and proofs[0]['target_id'] == target_id
               and catalog['admission_generation'] == generation(proofs[0]['scope'], proofs[0]['initialization_id'], proofs[0]['closure_id']),
               'SOURCE_RELEASE_CLOSURE_CHANGED')
    return proofs[0]


def recipe(selected, raw):
    value = rm.json_bytes(raw)
    rm.fields(value, 'schema_version source_release inventory runtime catalog approval', 'INVALID_RELEASE_FILE')
    rm.require(type(value['schema_version']) is int and value['schema_version'] == 1, 'INVALID_RELEASE_FILE')
    target = selected['application']
    proof = _source_proof(target, selected['application_target'], value['source_release'], value['catalog'])
    approval = value['approval']
    rm.fields(approval, 'uri sha256', 'INVALID_APPROVAL_REFERENCE')
    rm.require(rc.text(approval['uri']) and rc.is_digest(approval['sha256']), 'INVALID_APPROVAL_REFERENCE')
    runtime, catalog, inventory = value['runtime'], value['catalog'], value['inventory']
    fields = 'schema_version application_id environment function_arn ledger_table_arn request_queue_arn completion_queue_arn requests'
    rm.fields(runtime, fields + (' evidence_capture' if 'evidence_capture' in runtime else ''), 'INVALID_RUNTIME')
    if runtime.get('evidence_capture') is not None:
        from evidence import validate_config
        validate_config(runtime['evidence_capture'], target['application_id'], target['account_id'], target['region'])
        rm.require(runtime['evidence_capture'] == {
            'bucket': target['artifacts']['bucket'], 'kms_key_id': target['artifacts']['kms_key_id'],
            'prefix': f"job-recovery-evidence/{target['application_id']}/captures/"}, 'CAPTURE_DESTINATION_CHANGED')
    rm.fields(runtime['requests'], 'gate_table_arn catalog_approvals', 'INVALID_RUNTIME')
    scope = f"arn:{target['coordination']['table_arn'].split(':')[1]}"
    regional = f"{target['region']}:{target['account_id']}"
    name = f"{target['cloud_name']}-{target['environment']}-{target['application_id']}"
    expected = {'application_id': target['application_id'], 'environment': target['environment'],
                'function_arn': f'{scope}:lambda:{regional}:function:{name}-job-broker',
                'ledger_table_arn': f'{scope}:dynamodb:{regional}:table/{name}-job-execution-ledger',
                'request_queue_arn': f'{scope}:sqs:{regional}:{name}-job-broker-requests',
                'completion_queue_arn': f'{scope}:sqs:{regional}:{name}-job-broker-completion'}
    rm.require(type(runtime['schema_version']) is int and runtime['schema_version'] == 1
               and all(runtime[k] == v for k,v in expected.items())
               and runtime['requests']['gate_table_arn'] == f'{scope}:dynamodb:{regional}:table/{name}-job-admission-gate', 'RUNTIME_SCOPE_CHANGED')
    rm.require(proof['tables']['gate']['table_arn'] == runtime['requests']['gate_table_arn']
               and proof['tables']['ledger']['table_arn'] == runtime['ledger_table_arn'], 'SOURCE_JOB_TABLES_CHANGED')
    approvals = runtime['requests']['catalog_approvals']
    rm.fields(approvals, 'approved_cluster_arn approved_private_subnet_ids approved_security_groups_by_job', 'INVALID_NETWORK_APPROVAL')
    parsed = load_catalog(rc.canonical(catalog).decode(), approved_cluster_arn=approvals['approved_cluster_arn'],
                          approved_private_subnet_ids=frozenset(approvals['approved_private_subnet_ids']),
                          approved_security_groups_by_job={k:frozenset(v) for k,v in approvals['approved_security_groups_by_job'].items()})
    rm.require(parsed.application_id == target['application_id'] and parsed.environment == target['environment']
               and parsed.cluster_arn.startswith(f'{scope}:ecs:{regional}:cluster/'), 'CATALOG_SCOPE_CHANGED')
    rm.fields(inventory, 'jobs producer_roles', 'INVALID_INVENTORY')
    rm.require(inventory['jobs'] == {k:v['binding'] for k,v in catalog['jobs'].items()}, 'JOB_IDENTITIES_CHANGED')
    producers = inventory['producer_roles']
    rm.require(isinstance(producers, dict) and all(k.startswith(f'{scope}:iam::{target["account_id"]}:role/')
               and not any(c in k for c in '*?') for k in producers), 'PRODUCER_SCOPE_CHANGED')
    rm.require(set(producers.values()) == set(parsed.producers_by_role_id)
               and len(producers) == len(set(producers.values())), 'PRODUCER_IDENTITIES_CHANGED')
    return value


def verify_source_release(value, token, fetch=plan.github_request):
    executor = value['source_release']['binding']['executor']
    prefix = f"repos/{executor['repository']}/actions/runs/{executor['run_id']}"
    run = rm.json_bytes(fetch(prefix, token))
    expected_path = executor['workflow_ref'].removeprefix(executor['repository'] + '/').split('@')[0]
    rm.require(str(run['id']) == executor['run_id'] and run['run_attempt'] == 1 and run['event'] == 'workflow_dispatch'
               and run['head_sha'] == executor['workflow_sha'] and run['path'] == expected_path
               and run['head_branch'] == executor['workflow_ref'].split('@',1)[1].removeprefix('refs/heads/')
               and run['repository']['full_name'] == executor['repository'] and run['head_repository']['full_name'] == executor['repository']
               and run['status'] == 'completed' and run['conclusion'] == 'success', 'SOURCE_WORKFLOW_NOT_SUCCESSFUL')
    jobs = rm.json_bytes(fetch(prefix + '/attempts/1/jobs?per_page=100', token))
    rm.require(jobs['total_count'] == len(jobs['jobs']) <= 100, 'INCOMPLETE_SOURCE_JOB_EVIDENCE')
    for name in ('Apply approved saved plan', 'Record application release outcome'):
        matches = [job for job in jobs['jobs'] if job['name'] == name]
        rm.require(len(matches) == 1 and str(matches[0]['run_id']) == executor['run_id']
                   and matches[0]['head_sha'] == executor['workflow_sha'] and matches[0]['status'] == 'completed'
                   and matches[0]['conclusion'] == 'success', 'SOURCE_JOB_NOT_SUCCESSFUL')


def zip_bytes(files):
    output = BytesIO()
    with ZipFile(output, 'w', compression=ZIP_DEFLATED, compresslevel=9) as archive:
        for name, data in sorted(files.items()):
            rm.relative_path(name)
            entry = ZipInfo(name, (1980,1,1,0,0,0))
            entry.compress_type = ZIP_DEFLATED
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            archive.writestr(entry, data)
    result = output.getvalue()
    rm.require(len(result) <= MAX_PACKAGE and sum(map(len, files.values())) <= MAX_PACKAGE, 'PACKAGE_TOO_LARGE')
    return result


def build(selected, value, execution, vendor, root=ROOT):
    root = Path(root)
    files = {}
    for path in sorted(Path(vendor).rglob('*')):
        rm.require(not path.is_symlink(), 'SYMLINK_DEPENDENCY')
        if path.is_file():
            relative = path.relative_to(vendor).as_posix()
            # pip's CLI shebangs and install records contain machine-specific
            # paths. Lambda needs the package modules and distribution metadata.
            if relative.startswith('bin/') or ('.dist-info/' in relative and path.name in {'RECORD','INSTALLER','REQUESTED','direct_url.json'}):
                continue
            rm.require(path.suffix not in {'.pth','.pyc'} and '__pycache__' not in path.parts, 'UNAPPROVED_DEPENDENCY_FILE')
            files[relative] = plan.regular_bytes(path)
    source = root/'modules/ecs_job_broker/lambda'
    sources = {p.name:exact_file(root,p.relative_to(root).as_posix()) for p in sorted(source.glob('*.py'))}
    rm.require(sources and not set(sources) & set(files) and not {'runtime.json','catalog.json'} & set(files), 'PACKAGE_SOURCE_COLLISION')
    files.update(sources)
    # The executable contains trusted constraints only. Retain the reviewed
    # catalog as build evidence outside the ZIP, never as launch authority.
    files['runtime.json'] = rc.canonical(value['runtime'])
    package = zip_bytes(files)
    candidate = {'schema_version':2, 'execution_allowed':False, 'target_id':selected['id'],
                 'selection_sha256':rc.digest(selected), 'release_sha256':rc.digest(value),
                 'application_id':selected['application']['application_id'], 'environment':selected['application']['environment'],
                 'account_id':selected['application']['account_id'], 'region':selected['application']['region'],
                 'source_release':value['source_release'], 'inventory':value['inventory'], 'approval':value['approval'],
                 'build_catalog':value['catalog'], 'catalog_sha256':rc.digest(value['catalog']),
                 'runtime_sha256':rm.sha256(files['runtime.json']),
                 'zip_sha256':rm.sha256(package), 'source_files':{k:rm.sha256(v) for k,v in sources.items()},
                 'sdk_lock_sha256':rm.sha256(exact_file(root,'modules/ecs_job_broker/lambda/requirements-sdk.lock')),
                 'build':{k:execution[k] for k in ('repository','workflow_ref','workflow_sha','commit_sha','run_id','run_attempt')}}
    return package, candidate


def dependency_install(root, vendor, run=subprocess.run):
    rm.require(sys.version_info[:2] == (3,12), 'PYTHON_TOOLCHAIN_CHANGED')
    # Exact reviewed wheel hashes; no source distributions, hooks or ambient indexes.
    lock = root/'modules/ecs_job_broker/lambda/requirements-sdk.lock'
    with tempfile.TemporaryDirectory(prefix='broker-wheels-') as directory:
        run([sys.executable,'-m','pip','download','--isolated','--disable-pip-version-check','--only-binary=:all:',
             '--require-hashes','--no-deps','--index-url','https://pypi.org/simple','-r',str(lock),'-d',directory], check=True)
        run([sys.executable,'-m','pip','install','--isolated','--disable-pip-version-check','--only-binary=:all:',
             '--require-hashes','--no-deps','--no-index','--find-links',directory,'--no-compile','-r',str(lock),'--target',str(vendor)], check=True)


def put_version(s3, storage, key, body, content_type):
    response = s3.put_object(Bucket=storage['bucket'], Key=key, Body=body, ContentType=content_type,
                             ServerSideEncryption='aws:kms', SSEKMSKeyId=storage['kms_key_id'], BucketKeyEnabled=True)
    version = response.get('VersionId')
    rm.require(rc.text(version) and version != 'null', 'VERSIONED_PUBLICATION_REQUIRED')
    observed = s3.get_object(Bucket=storage['bucket'], Key=key, VersionId=version)
    rm.require(observed.get('VersionId') == version and observed.get('ServerSideEncryption') == 'aws:kms'
               and observed.get('SSEKMSKeyId') == storage['kms_key_id']
               and observed['Body'].read(MAX_PACKAGE+1) == body, 'PUBLISHED_VERSION_CHANGED')
    return {'bucket':storage['bucket'], 'key':key, 'version_id':version, 'sha256':rm.sha256(body)}


def publish(selected, value, execution, package, candidate, expected_digest, s3):
    rm.require(execution['job'] == 'publish' and execution['run_attempt'] == 1, 'WRONG_PUBLISH_JOB')
    rm.require(rc.digest(candidate) == expected_digest and candidate['zip_sha256'] == rm.sha256(package)
               and candidate['selection_sha256'] == rc.digest(selected) and candidate['release_sha256'] == rc.digest(value)
               and candidate['build'] == {k:execution[k] for k in ('repository','workflow_ref','workflow_sha','commit_sha','run_id','run_attempt')},
               'CANDIDATE_CHANGED')
    rm.require(type(candidate['schema_version']) is int and candidate['schema_version'] == 2
               and candidate['execution_allowed'] is False
               and candidate['target_id'] == selected['id'], 'INVALID_BUILD_CANDIDATE')
    _package_recipe(selected, candidate, package)
    storage = selected['application']['artifacts']
    prefix = f"{selected['key_prefix']}{execution['run_id']}/1/"
    package_ref = put_version(s3, storage, prefix+'broker.zip', package, 'application/zip')
    manifest = {**candidate, 'package':package_ref}
    manifest_ref = put_version(s3, storage, prefix+'manifest.json', rc.canonical(manifest), 'application/json')
    return {'schema_version':1, 'execution_allowed':False, 'status':'CANDIDATE_PUBLISHED', 'package':package_ref, 'manifest':manifest_ref}


def validate_promotion(target):
    promotion = target['broker_artifact']
    rm.fields(promotion, 'manifest receipt', 'INVALID_PROMOTION')
    manifest, receipt = promotion['manifest'], promotion['receipt']
    rm.fields(receipt, 'schema_version execution_allowed status package manifest', 'INVALID_PUBLICATION_RECEIPT')
    version = manifest['schema_version']
    rm.require(type(receipt['schema_version']) is int and receipt['schema_version'] == 1
               and receipt['execution_allowed'] is False and receipt['status'] == 'CANDIDATE_PUBLISHED'
               and type(version) is int and version in (1, 2) and manifest['execution_allowed'] is False
               and receipt['package'] == manifest['package'] and receipt['manifest']['sha256'] == rc.digest(manifest)
               and manifest['zip_sha256'] == receipt['package']['sha256']
               and all(manifest[k] == target[k] for k in ('application_id','environment','account_id','region')),
               'PROMOTION_BINDING_CHANGED')
    prefix = f"broker-artifacts/{target['application_id']}/{manifest['build']['run_id']}/1/"
    for kind, filename in (('package','broker.zip'),('manifest','manifest.json')):
        reference = receipt[kind]
        rm.fields(reference, 'bucket key version_id sha256', 'INVALID_VERSION_REFERENCE')
        rm.require(reference['bucket'] == target['artifacts']['bucket'] and reference['key'] == prefix+filename
                   and rc.text(reference['version_id']) and reference['version_id'] != 'null'
                   and rc.is_digest(reference['sha256']), 'PROMOTED_OBJECT_CHANGED')
    rm.require(all(rc.is_digest(manifest[k]) for k in ('runtime_sha256','catalog_sha256','sdk_lock_sha256','release_sha256')),
               'INVALID_PROMOTED_DIGEST')
    if version == 1:
        rm.require(job_launchers.SELECTION not in target
                   and 'build_catalog' not in manifest and rc.text(manifest.get('admission_generation')),
                   'INVALID_LEGACY_PROMOTION')
    else:
        catalog = _build_catalog(manifest)
        inventory = manifest['inventory']['jobs']
        rm.require(inventory == {k: job['binding'] for k, job in catalog['jobs'].items()}, 'JOB_IDENTITIES_CHANGED')
        job_launchers.validate_selection(target, inventory)
    binding = manifest['source_release']['binding']
    rm.require(manifest['source_release']['state'] == 'COMPLETED' and manifest['source_release']['outcome'] == 'SUCCEEDED'
               and binding['scope'] == rm.scope(target) and binding['kind'] == 'application'
               and binding['backend'] == {k:target['backend'][k] for k in ('bucket','key','region','workspace')}, 'PROMOTED_RELEASE_SCOPE_CHANGED')
    return promotion


def _build_catalog(manifest):
    catalog = manifest.get('build_catalog')
    rm.require('admission_generation' not in manifest and isinstance(catalog, dict)
               and rc.digest(catalog) == manifest['catalog_sha256'], 'BUILD_CATALOG_CHANGED')
    return catalog


def promoted_inputs(target, source, foundation, generation, *, target_id=None, proof=None):
    """Select only a pinned ZIP. Release inputs never select a catalog or authorize opening."""
    promotion = validate_promotion(target)
    manifest = promotion['manifest']
    binding = manifest['source_release']['binding']
    rm.require(binding['foundation'] == foundation, 'STALE_BROKER_APPROVAL')
    if manifest['schema_version'] == 1:
        # Legacy executables contain release data. Never reuse them for a new release.
        rm.require(binding['source_revision'] == source['revision'] and generation == manifest['admission_generation'],
                   'STALE_BROKER_APPROVAL')
    else:
        from job_admission import generation as generation_for
        original = _source_proof(target, target_id, manifest['source_release'], manifest['build_catalog'])
        # prepare_plan validates the current application proof before selection.
        # A new closure may change the generation, but cannot replace the gate,
        # ledger, initialization, or the policy under which they were reviewed.
        rm.require(proof is not None and proof['mode'] == 'DRAINED'
                   and all(proof[k] == original[k] for k in ('scope','target_id','policy_sha256','tables','initialization_id'))
                   and (proof == original or (proof['closure_id'] != original['closure_id']
                                              and proof['gate_revision'] > original['gate_revision']))
                   and generation == generation_for(proof['scope'], proof['initialization_id'], proof['closure_id']),
                   'BROKER_JOB_PROOF_CHANGED')
    return {k:promotion['receipt']['package'][k] for k in ('bucket','key','version_id')}


def fetch_promoted(target, s3):
    promotion = validate_promotion(target)
    manifest, reference = promotion['manifest'], promotion['receipt']['package']
    response = s3.get_object(**{k:reference[v] for k,v in (('Bucket','bucket'),('Key','key'),('VersionId','version_id'))})
    body = response['Body'].read(MAX_PACKAGE+1)
    rm.require(len(body) <= MAX_PACKAGE and response.get('VersionId') == reference['version_id']
               and response.get('ServerSideEncryption') == 'aws:kms' and response.get('SSEKMSKeyId') == target['artifacts']['kms_key_id']
               and rm.sha256(body) == reference['sha256'], 'PROMOTED_PACKAGE_CHANGED')
    selected = {'application':target, 'application_target':manifest['source_release']['binding']['target_id']}
    return _package_recipe(selected, manifest, body)


def _package_recipe(selected, manifest, body):
    """Verify the exact reviewed recipe at both publication and Apply."""
    with ZipFile(BytesIO(body)) as archive:
        entries = archive.infolist()
        rm.require(sum(item.file_size for item in entries) <= MAX_PACKAGE and len({item.filename for item in entries}) == len(entries), 'INVALID_PACKAGE_ENTRIES')
        for item in entries:
            rm.relative_path(item.filename)
            rm.require((item.external_attr >> 16) & 0o170000 != 0o120000, 'PACKAGE_SYMLINK')
        legacy = manifest['schema_version'] == 1
        rm.require(('catalog.json' in archive.namelist()) == legacy and 'runtime.json' in archive.namelist(),
                   'PACKAGE_LAYOUT_CHANGED')
        runtime = archive.read('runtime.json')
        catalog = archive.read('catalog.json') if legacy else rc.canonical(_build_catalog(manifest))
    rm.require(rm.sha256(runtime) == manifest['runtime_sha256'] and rm.sha256(catalog) == manifest['catalog_sha256'], 'PACKAGE_CONFIGURATION_CHANGED')
    value = {k:manifest[k] for k in ('source_release','inventory','approval')}
    value.update(schema_version=1, runtime=rm.json_bytes(runtime), catalog=rm.json_bytes(catalog))
    rm.require(rc.digest(value) == manifest['release_sha256'], 'BUILD_RECIPE_CHANGED')
    return recipe(selected, rc.canonical(value))


def check_deployment(values, prepared, value, *, output_changes=None, resource_changes=(), resource_drift=(), applied=False):
    # A new Lambda makes the aggregate broker output unknown during Plan.
    # Require only established inventory outputs; inspect queue/ledger resources
    # directly and check the new function's known configuration below.
    outputs = {k:values['outputs'][k]['value'] for k in ('scheduler','job_infrastructure','foundation')}
    manifest = prepared['resolved']['configuration']['broker_artifact']['manifest']
    promotion = None
    if manifest['schema_version'] == 2:
        rm.require(manifest['inventory'] == value['inventory'], 'PLANNED_JOB_IDENTITIES_CHANGED')
        promotion = job_launchers.verify(values, prepared, output_changes=output_changes,
                                         resource_changes=resource_changes, resource_drift=resource_drift, applied=applied)
    else:
        jobs = values['outputs']['jobs']['value']
        bindings = {k:{'task_definition_arn':j['task_definition']['arn'], 'execution_role_arn':j['execution_role']['arn'],
                       'task_role_arn':j['task_role']['arn'], 'launcher_role_arn':j['launcher_role']['arn']} for k,j in jobs.items()}
        rm.require(bindings == value['inventory']['jobs'], 'PLANNED_JOB_IDENTITIES_CHANGED')
        if 'launcher_task_definition_arns' in values['outputs']:
            rm.require(values['outputs']['launcher_task_definition_arns'].get('value') ==
                       {k: b['task_definition_arn'] for k, b in bindings.items()}, 'LAUNCHER_SELECTION_CHANGED')
    roles = outputs['scheduler']['execution_roles']
    producers = value['inventory']['producer_roles']
    rm.require(all(producers.get(role['arn']) == role['unique_id'] for role in roles.values())
               and set(producers) == {r['arn'] for r in roles.values()} | set(prepared['inputs'].get('on_demand_producer_role_arns', [])), 'PLANNED_PRODUCERS_CHANGED')
    runtime = value['runtime']
    # Keep this independently known when the aggregate broker output contains a new Lambda ARN.
    capture = values['outputs'].get('evidence_capture', {}).get('value')
    rm.require(runtime.get('evidence_capture') == capture == prepared['inputs'].get('evidence_capture'), 'PLANNED_CAPTURE_CHANGED')
    network = runtime['requests']['catalog_approvals']
    rm.require(network['approved_cluster_arn'] == outputs['foundation']['ecs']['cluster_arn']
               and set(network['approved_private_subnet_ids']) <= set(outputs['foundation']['network']['compute_private_subnet_ids_by_az'].values()),
               'PLANNED_FOUNDATION_NETWORK_CHANGED')
    resources = apply.state_resources(values['root_module'])
    queue_arns = {r['values'].get('arn') for r in resources if r['type'] == 'aws_sqs_queue'}
    ledger_arns = {r['values'].get('arn') for r in resources if r['type'] == 'aws_dynamodb_table'}
    rm.require({runtime['request_queue_arn'], runtime['completion_queue_arn']} <= queue_arns
               and runtime['ledger_table_arn'] in ledger_arns
               and outputs['job_infrastructure']['admission_gate']['table_arn'] == runtime['requests']['gate_table_arn'], 'PLANNED_RUNTIME_CHANGED')
    functions = [r['values'] for r in resources if r['type'] == 'aws_lambda_function']
    package = prepared['inputs']['broker_lambda_package']
    rm.require(len(functions) == 1 and functions[0]['function_name'] == runtime['function_arn'].split(':')[-1]
               and functions[0]['s3_bucket'] == package['bucket'] and functions[0]['s3_key'] == package['key']
               and functions[0]['s3_object_version'] == package['version_id'] and functions[0]['runtime'] == 'python3.12'
               and functions[0]['handler'] == 'broker.lambda_handler' and functions[0]['architectures'] == ['x86_64']
               and functions[0]['kms_key_arn'] == outputs['foundation']['security']['lambda_kms_key_arn'], 'PLANNED_BROKER_PACKAGE_CHANGED')
    apply.disabled_resources(resources)
    return promotion


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('stage', choices=('select','build','publish'))
    args = parser.parse_args()
    env = os.environ
    try:
        execution = plan.identity(env)
        rm.require(plan.git_head(ROOT) == execution['commit_sha'] and plan.git_clean(ROOT), 'PLATFORM_CHECKOUT_CHANGED')
        selected = select(exact_file(ROOT,CONFIG_ROOT+'/targets.json'), exact_file(ROOT,'.github/application-release/targets.json'), env['RELEASE_TARGET'], execution)
        release_id = env['BROKER_RELEASE_ID']
        rm.require(re.fullmatch(r'[A-Za-z0-9_-]+',release_id) is not None, 'INVALID_RELEASE_SELECTOR')
        selected['release_file'] = CONFIG_ROOT+'/releases/'+release_id+'.json'
        value = recipe(selected, exact_file(ROOT,selected['release_file']))
        if args.stage == 'select':
            plan.emit('selected',selected,env)
            return 0
        rm.require(execution['job'] == args.stage, 'WRONG_WORKFLOW_JOB')
        token = env['RELEASE_GITHUB_TOKEN']
        jobs = apply.github_state(execution,token)
        verify_source_release(value,token)
        work = Path(env['RUNNER_TEMP']) / f"broker-artifact-{execution['run_id']}-1"
        if args.stage == 'build':
            rm.require(not any(env.get(k) for k in ('AWS_ACCESS_KEY_ID','AWS_SECRET_ACCESS_KEY','AWS_SESSION_TOKEN')), 'BUILD_HAS_AWS_CREDENTIALS')
            work.mkdir(mode=0o700)
            with tempfile.TemporaryDirectory(prefix='broker-vendor-') as vendor:
                dependency_install(ROOT,Path(vendor))
                package,candidate = build(selected,value,execution,vendor)
            plan.write_private(work/'broker.zip',package)
            plan.write_private(work/'candidate.json',rc.canonical(candidate))
            plan.emit('candidate_sha256',rc.digest(candidate),env)
            plan.emit('directory',str(work),env)
        else:
            apply.observed_job(jobs,execution,'build',completed=True,job_names={'build':'Build protected broker package'})
            package = plan.regular_bytes(work/'broker.zip')
            candidate = rm.json_bytes(plan.regular_bytes(work/'candidate.json'))
            apply.evidence_reference(execution, 'candidate', candidate, env['BROKER_BUILD_ARTIFACT_ID'], token, artifact_prefix='broker')
            client = plan.aws_session(env,selected['application']['region'],selected['publisher']['publisher_role_arn'])
            receipt = publish(selected,value,execution,package,candidate,env['BROKER_CANDIDATE_SHA256'],client('s3'))
            plan.emit('receipt',receipt,env)
            with Path(env['GITHUB_STEP_SUMMARY']).open('a') as summary:
                summary.write('Published candidate; protected promotion still required. No execution authority.\n\n```json\n'+rc.canonical(receipt).decode()+'\n```\n')
        return 0
    except Exception:
        print('Broker artifact step failed; no promotion, activation or automatic retry. Inspect retained versions before a fresh dispatch.',file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())

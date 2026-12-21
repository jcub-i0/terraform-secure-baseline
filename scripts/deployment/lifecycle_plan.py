"""Saved lifecycle plans and isolated Terraform execution, with private diagnostics.

Only reviewed source executes under retirement credentials. No function here can
mutate coordination records, alter writer fences, or retry Terraform execution.
"""
import base64
from copy import deepcopy
from io import BytesIO
import os
from pathlib import Path
import stat
import subprocess
from urllib.parse import quote
from zipfile import ZipFile, ZIP_DEFLATED

import application_release_apply as apply
import application_release_plan as plan
import broker_artifact as broker
import job_launchers
import foundation_release as foundation
import lifecycle_workflow as workflow
import release_coordinator as rc
import release_manifest as rm

FILES = {'plan.tfplan', 'plan.txt', 'metadata.json', 'inputs.json', 'backend.json', rm.LOCK_FILE}


def context(selected, packet):
    target, _, kind = workflow.workload(selected, packet['request']['workload'])
    return {'schema_version': 1, 'packet_sha256': rc.digest(packet), 'kind': kind,
            'source': packet['source'], 'terraform_version': target['terraform_version'],
            'mode': 'apply' if packet['request']['command'] == 'prepare' else 'destroy'}


def prepare(selected, packet, checkout):
    target, _, kind = workflow.workload(selected, packet['request']['workload'])
    source = packet['source']
    rm.require(source['repository'] == target['source']['repository'] and source['root'] == target['source']['root']
               and source['ref'] in target['source']['allowed_refs'] and rc.is_digest(source['revision'], 40)
               and plan.git_head(checkout) == source['revision'] and plan.git_clean(checkout), 'SOURCE_CHECKOUT_CHANGED')
    root = rm.checkout_root(checkout, source['root'])
    rm.require(not any(p.name in {'terraform.tfvars', 'terraform.tfvars.json'} or
               p.name.endswith(('.auto.tfvars', '.auto.tfvars.json', '.tfstate', '.tfstate.backup')) for p in root.iterdir()),
               'AMBIENT_ROOT_INPUTS')
    filename = foundation.INPUT_SOURCE if kind == 'foundation' else plan.INPUT_SOURCE
    inputs = rm.json_bytes(plan.regular_bytes(root / filename))
    rm.require(isinstance(inputs, dict), 'INVALID_INPUTS')
    common = {k: target[k] for k in ('cloud_name', 'environment')}
    common['primary_region'] = target['region']
    if kind == 'foundation':
        common.update(production_retirement_mode=inputs.get('deployment_profile') == 'production', job_retirement_mode=True)
        rm.require(not set(common) & set(inputs), 'PROTECTED_INPUT_OVERRIDE')
        publication = inputs.get('foundation_application_contract')
        rm.require(isinstance(publication, dict) and 'foundation_revision' not in publication, 'PUBLICATION_INPUT_REQUIRED')
        publication['foundation_revision'] = source['revision']
        rm.require(set(inputs.get('job_admission_applications', [])) == {v['application_id'] for v in selected['applications'].values()},
                   'JOB_INVENTORY_CHANGED')
    else:
        rm.require('jobs' in inputs and set(inputs) <= rm.APPLICATION_INPUTS, 'PROTECTED_INPUT_OVERRIDE')
        common.update({k: deepcopy(target[k]) for k in ('application_id', 'account_id', 'runtime_permissions_boundary_arns')})
        common.update(retirement_mode=True, expected_publication=deepcopy(packet['evidence']['assessment']['expected_publication']))
        # Retirement keeps the reviewed, version-pinned runtime package. It does
        # not promote a new package or change the already disabled runtime posture.
        if 'broker_artifact' in target:
            promoted = broker.validate_promotion(target)
            common['broker_lambda_package'] = {k: promoted['receipt']['package'][k] for k in ('bucket', 'key', 'version_id')}
            common.update(job_launchers.protected_inputs(target, inputs['jobs']))
    inputs.update(common)
    return root, inputs, {k: v for k, v in target['backend'].items() if k != 'workspace'}


def package_paths(kind, inputs, mode):
    # Saved Destroy plans do not deploy Lambda code. Partial teardown must not
    # require archive data sources or a rebuild of already removed functions.
    if mode == 'destroy':
        return []
    return list(foundation.AUTOMATION_PACKAGES + (foundation.RESTORE_PACKAGES if inputs.get('restore_validation_enabled', False) else ())) if kind == 'foundation' else []


def posture(document, selected, packet, *, final=False):
    target, _, kind = workflow.workload(selected, packet['request']['workload'])
    root = document.get('values' if final else 'planned_values', {}).get('root_module', {})
    resources = apply.state_resources(root)
    managed = [v for v in resources if v.get('mode', 'managed') == 'managed']
    if packet['request']['command'] == 'destroy':
        rm.require(not managed, 'DESTROY_HAS_REMAINING_MANAGED_RESOURCES')
        if not final and any(v['mode'] == 'ABSENT' for v in packet['evidence']['assessment']['applications'].values()):
            prior = apply.state_resources(document.get('prior_state', {}).get('values', {}).get('root_module', {}))
            rm.require(not any(v.get('mode', 'managed') == 'managed' for v in prior)
                       and not any(v.get('mode', 'managed') == 'managed' and v['change'].get('before') is not None
                                   for v in document.get('resource_changes', [])), 'ABSENCE_REQUIRES_NO_OP_DESTROY')
        return
    if not final:
        rm.require(all(set(v['change']['actions']) <= {'no-op', 'read', 'update'} for v in document.get('resource_changes', [])),
                   'PREPARATION_CANNOT_CREATE_OR_DESTROY_RESOURCES')
    if kind == 'application':
        apply.disabled_resources(resources)
    else:
        # Foundation has unrelated active functions/rules. Restrict the runtime
        # delivery assertion to job resources rather than disabling the platform.
        apply.disabled_resources([v for v in resources if 'job_' in v['address'] or 'job-' in v['address']])
    if kind == 'foundation':
        for resource in managed:
            if resource['type'] == 'aws_ecs_service':
                rm.require(resource['values'].get('desired_count') == 0, 'RETIREMENT_CANNOT_RESTART_SERVICE')
            if resource['type'] == 'aws_appautoscaling_target' and resource['values'].get('service_namespace') == 'ecs':
                rm.require(resource['values'].get('min_capacity') == 0, 'RETIREMENT_CANNOT_RAISE_SERVING_FLOOR')
            flag = {'aws_db_instance': 'deletion_protection', 'aws_lb': 'enable_deletion_protection', 'aws_networkfirewall_firewall': 'delete_protection'}.get(resource['type'])
            if flag:
                rm.require(resource['values'].get(flag) is False, 'FOUNDATION_PREPARATION_INCOMPLETE')
    required = ({f"{target['cloud_name']}-{target['environment']}-{target['application_id']}-job-execution-ledger"}
                if kind == 'application' else {f"{v['cloud_name']}-{v['environment']}-{v['application_id']}-job-admission-gate" for v in selected['applications'].values()})
    seen = set()
    for value in managed:
        if value['type'] == 'aws_dynamodb_table' and value['values'].get('name') in required:
            rm.require(value['values'].get('deletion_protection_enabled') is False, 'RETIREMENT_PREPARATION_INCOMPLETE')
            seen.add(value['values']['name'])
    rm.require(seen == required, 'RETIREMENT_TABLE_INVENTORY_CHANGED')


def unpack(raw):
    rm.require(isinstance(raw, bytes) and len(raw) <= rm.MAX_BUNDLE_BYTES, 'BUNDLE_SIZE_LIMIT')
    with ZipFile(BytesIO(raw)) as archive:
        entries = archive.infolist()
        rm.require(sum(v.file_size for v in entries) <= rm.MAX_BUNDLE_BYTES
                   and len({v.filename for v in entries}) == len(entries)
                   and all(not v.is_dir() and not (v.flag_bits & 1) and stat.S_IFMT(v.external_attr >> 16) in {0, stat.S_IFREG} for v in entries),
                   'UNSAFE_BUNDLE')
        files = {v.filename: archive.read(v) for v in entries}
    rm.require(FILES <= set(files), 'INCOMPLETE_BUNDLE')
    meta, inputs = rm.json_bytes(files['metadata.json']), rm.json_bytes(files['inputs.json'])
    rm.require(set(files) == FILES | set(package_paths(meta['kind'], inputs, meta['mode'])), 'UNEXPECTED_BUNDLE_FILES')
    rm.require(meta['files_sha256'] == {k: rm.sha256(v) for k, v in files.items() if k != 'metadata.json'}, 'BUNDLE_FILES_CHANGED')
    return files


def check_candidate(selected, packet, candidate):
    rm.fields(candidate, 'schema_version packet_sha256 artifact', 'INVALID_PLAN_RECEIPT')
    artifact = candidate['artifact']
    rm.fields(artifact, 'bucket key version_id bundle_sha256 plan_sha256', 'INVALID_PLAN_VERSION')
    target = workflow.target_binding(selected, packet['request']['workload'])
    rm.require(candidate['schema_version'] == 1 and candidate['packet_sha256'] == rc.digest(packet)
               and artifact['bucket'] == selected['resolved']['configuration']['artifacts']['bucket']
               and artifact['key'] == target['artifact_prefix'] + packet['execution']['run_id'] + '/1/plan.zip'
               and rc.text(artifact['version_id']) and artifact['version_id'] != 'null'
               and all(rc.is_digest(artifact[k]) for k in ('bundle_sha256', 'plan_sha256')), 'PLAN_RECEIPT_CHANGED')


def verify_bytes(selected, packet, candidate, raw):
    check_candidate(selected, packet, candidate)
    files = unpack(raw)
    meta = rm.json_bytes(files['metadata.json'])
    rm.require({k: v for k, v in meta.items() if k != 'files_sha256'} == context(selected, packet)
               and rm.sha256(raw) == candidate['artifact']['bundle_sha256']
               and rm.sha256(files['plan.tfplan']) == candidate['artifact']['plan_sha256'], 'PLAN_CONTENT_CHANGED')
    target, _, _ = workflow.workload(selected, packet['request']['workload'])
    rm.require(rm.json_bytes(files['backend.json']) == {k: v for k, v in target['backend'].items() if k != 'workspace'}, 'PLAN_BACKEND_CHANGED')
    return files


def verify_candidate(selected, packet, candidate, s3):
    check_candidate(selected, packet, candidate)
    artifact = candidate['artifact']
    reference = {'uri': f"s3://{artifact['bucket']}/{artifact['key']}?versionId={quote(artifact['version_id'], safe='')}",
                 'sha256': artifact['bundle_sha256']}
    raw = workflow.read_reference(s3, reference, artifact['bucket'])
    verify_bytes(selected, packet, candidate, raw)
    return raw


def publish(selected, packet, work, s3):
    raw = plan.regular_bytes(work / 'plan.zip')
    files = unpack(raw)
    target, _, _ = workflow.workload(selected, packet['request']['workload'])
    storage = target['artifacts']
    prefix = workflow.target_binding(selected, packet['request']['workload'])['artifact_prefix']
    key = prefix + packet['execution']['run_id'] + '/1/plan.zip'
    checksum = base64.b64encode(bytes.fromhex(rm.sha256(raw))).decode()
    response = s3.put_object(Bucket=storage['bucket'], Key=key, Body=raw, ContentType='application/zip',
                             ServerSideEncryption='aws:kms', SSEKMSKeyId=storage['kms_key_id'],
                             BucketKeyEnabled=True, ChecksumSHA256=checksum)
    rm.require(response.get('ResponseMetadata', {}).get('HTTPStatusCode') == 200
               and response.get('ResponseMetadata', {}).get('RetryAttempts') == 0
               and rc.text(response.get('VersionId')) and response['VersionId'] != 'null'
               and response.get('ChecksumSHA256') == checksum, 'UPLOAD_ACKNOWLEDGEMENT_UNKNOWN')
    ref = {'bucket': storage['bucket'], 'key': key, 'version_id': response['VersionId']}
    candidate = {'schema_version': 1, 'packet_sha256': rc.digest(packet),
                 'artifact': {k: ref[k] for k in ('bucket', 'key', 'version_id')} |
                             {'bundle_sha256': rm.sha256(raw), 'plan_sha256': rm.sha256(files['plan.tfplan'])}}
    verify_bytes(selected, packet, candidate, raw)
    return candidate


def run_plan(selected, packet, checkout, work, env, run=subprocess.run):
    root, inputs, backend = prepare(selected, packet, checkout)
    target, _, kind = workflow.workload(selected, packet['request']['workload'])
    rm.require(not (root / '.terraform').exists(), 'REUSED_TERRAFORM_DIRECTORY')
    work.mkdir(mode=0o700)
    (work / 'tmp').mkdir(mode=0o700)
    plan.write_private(work / 'terraform.rc', b'disable_checkpoint = true\n')
    for name, body in {'inputs.json': rc.canonical(inputs), 'backend.json': rc.canonical(backend), rm.LOCK_FILE: plan.regular_bytes(root / rm.LOCK_FILE)}.items():
        plan.write_private(work / name, body)
    child = plan.terraform_environment(env, work, target)
    # Restore packages are built before AWS credentials are acquired by the
    # workflow. Retain the exact bytes used for this plan, including automation.
    packages = package_paths(kind, inputs, context(selected, packet)['mode'])
    with (work / 'terraform.log').open('xb') as log:
        os.chmod(work / 'terraform.log', 0o600)
        def command(args, output=log):
            return run(['terraform', f'-chdir={root}', *args], env=child, stdin=subprocess.DEVNULL, stdout=output, stderr=log, check=True)
        def show(args, name):
            with (work / name).open('xb') as output:
                os.chmod(work / name, 0o600)
                command(args, output)
            return rm.json_bytes(plan.regular_bytes(work / name))
        command(['init', '-input=false', '-no-color', '-reconfigure', '-lockfile=readonly', f'-backend-config={work / "backend.json"}'])
        plan.verify_backend(root, backend)
        rm.require(show(['version', '-json'], 'version.json')['terraform_version'] == target['terraform_version'], 'TOOLCHAIN_CHANGED')
        mode = ['-destroy'] if packet['request']['command'] == 'destroy' else []
        command(['plan', '-input=false', '-no-color', *mode, '-lock-timeout=60s', f'-out={work / "plan.tfplan"}', f'-var-file={work / "inputs.json"}'])
        posture(show(['show', '-json', str(work / 'plan.tfplan')], 'planned.json'), selected, packet)
        with (work / 'plan.txt').open('xb') as output:
            os.chmod(work / 'plan.txt', 0o600)
            command(['show', '-no-color', str(work / 'plan.tfplan')], output)
    rm.require(plan.regular_bytes(root / rm.LOCK_FILE) == plan.regular_bytes(work / rm.LOCK_FILE), 'LOCKFILE_CHANGED')
    # The source root and protected inputs are reconstructed again before upload.
    rm.require(prepare(selected, packet, checkout)[1:] == (inputs, backend), 'PLAN_INPUTS_CHANGED')
    files = {name: plan.regular_bytes(work / name) for name in FILES - {'metadata.json'}}
    files.update({name: plan.regular_bytes(checkout / name) for name in packages})
    files['metadata.json'] = rc.canonical(context(selected, packet) | {'files_sha256': {k: rm.sha256(v) for k, v in files.items()}})
    output = BytesIO()
    with ZipFile(output, 'w', compression=ZIP_DEFLATED) as archive:
        for name, body in sorted(files.items()):
            archive.writestr(name, body)
    plan.write_private(work / 'plan.zip', output.getvalue())


def run_execute(selected, packet, execution, handoff, candidate, checkout, work, env, run=subprocess.run):
    apply.require_stage(execution, 'execute')
    workflow.check_grant(execution, handoff)
    root, inputs, backend = prepare(selected, packet, checkout)
    target, _, kind = workflow.workload(selected, packet['request']['workload'])
    files = verify_bytes(selected, packet, candidate, plan.regular_bytes(work / 'plan.zip'))
    rm.require(files['inputs.json'] == rc.canonical(inputs) and files[rm.LOCK_FILE] == plan.regular_bytes(root / rm.LOCK_FILE)
               and handoff['binding']['artifact'] == candidate['artifact'], 'SAVED_INPUTS_CHANGED')
    rm.require(not (root / '.terraform').exists(), 'REUSED_TERRAFORM_DIRECTORY')
    # Never extract arbitrary archive paths. The allow-list is derived locally.
    for name, body in files.items():
        if name in FILES:
            plan.write_private(work / name, body)
        else:
            destination = checkout / name
            rm.require(destination.resolve().is_relative_to(checkout.resolve()) and not destination.is_symlink(), 'PACKAGE_PATH_CHANGED')
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(body)
    (work / 'tmp').mkdir(mode=0o700)
    plan.write_private(work / 'terraform.rc', b'disable_checkpoint = true\n')
    child = plan.terraform_environment(env, work, target)
    result = {k: handoff['grant'][k] for k in ('operation_id', 'binding_sha256', 'execution_claim_id')}
    result.update(terraform_exit_code=None, acceptance='UNKNOWN')
    with (work / 'terraform.log').open('xb') as log:
        os.chmod(work / 'terraform.log', 0o600)
        def command(args, output=log):
            return run(['terraform', f'-chdir={root}', *args], env=child, stdin=subprocess.DEVNULL, stdout=output, stderr=log, check=True)
        def show(args, name):
            with (work / name).open('xb') as output:
                os.chmod(work / name, 0o600)
                command(args, output)
            return rm.json_bytes(plan.regular_bytes(work / name))
        try:
            command(['init', '-input=false', '-no-color', '-reconfigure', '-lockfile=readonly', f'-backend-config={work / "backend.json"}'])
            plan.verify_backend(root, backend)
            rm.require(show(['version', '-json'], 'version.json')['terraform_version'] == target['terraform_version'], 'TOOLCHAIN_CHANGED')
            posture(show(['show', '-json', str(work / 'plan.tfplan')], 'planned.json'), selected, packet)
            rm.require(plan.regular_bytes(work / 'plan.tfplan') == files['plan.tfplan'], 'SAVED_PLAN_CHANGED')
            command(['apply', '-input=false', '-no-color', str(work / 'plan.tfplan')])
            result['terraform_exit_code'] = 0
            posture(show(['show', '-json'], 'state.json'), selected, packet, final=True)
            result['acceptance'] = 'PASSED'
        except subprocess.CalledProcessError as error:
            result['terraform_exit_code'] = error.returncode
        except Exception:
            pass  # Keep UNKNOWN and ownership held. Never print private diagnostics.
    return result

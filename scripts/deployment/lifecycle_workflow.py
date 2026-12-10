#!/usr/bin/env python3
"""Protected lifecycle workflow adapter; no workflow AWS job is enabled.

Protected attestations assess quiescence and cleanup. This adapter authenticates
scope, immutable evidence, review and job provenance; the record controller owns
transitions. Terraform executes only in the separate retirement jobs.
"""
import argparse
from copy import deepcopy
from datetime import datetime, timezone
import os
from pathlib import Path
import re
import sys
from urllib.parse import parse_qs, unquote, urlsplit

import application_release_apply as apply
import application_release_plan as plan
import foundation_release as foundation
import job_fencing as fencing
import job_release as jobs
import lifecycle_records as records
import release_coordinator as rc
import release_manifest as rm
import release_operator as operator

ROOT = Path(__file__).resolve().parents[2]
COMMANDS = {'status', 'begin-lifecycle', 'prepare', 'destroy', 'cancel-before-execution',
            'resolve', 'cancel-lifecycle', 'complete-lifecycle'}
STEPS = {'prepare', 'destroy'}
JOB_NAMES = {'inspect': 'Inspect lifecycle decision', 'plan': 'Plan lifecycle change',
             'approve': 'Approve lifecycle decision', 'admit': 'Admit lifecycle change',
             'execute': 'Execute lifecycle saved plan', 'record': 'Record lifecycle result'}
POLICY_FIELDS = 'plan_environment execution_environment plan_role_arn execution_role_arn upload_role_arn download_role_arn'


def selection(root, identifier, execution):
    """Compose existing protected registrations; dispatch never supplies authority."""
    read = lambda name: plan.regular_bytes(root / '.github' / name)
    # Reuse the operator's scope/authority validation; check this workflow's real
    # identity separately. No identity supplied by a dispatch is substituted.
    expected = execution['repository'] + '/.github/workflows/lifecycle.yml@' + execution['ref']
    rm.require(execution['workflow_ref'] == expected, 'WORKFLOW_CHANGED')
    reused = dict(execution, workflow_ref=expected.replace('/lifecycle.yml@', '/release-operator.yml@'))
    selected = operator.select_target(read('release-operator/targets.json'), read('foundation-release/targets.json'),
                                     read('application-release/targets.json'), read('application-release/coordinators.json'),
                                     identifier, reused)
    target = selected['resolved']['configuration']
    registered = foundation.registry(read('application-release/targets.json'))
    applications = {k: v for k, v in registered.items() if v['environment'] == target['environment']}
    policy = foundation.registry(read('lifecycle/targets.json'))[identifier]
    rm.fields(policy, 'foundation applications', 'INVALID_LIFECYCLE_POLICY')
    rm.require(set(policy['applications']) == set(applications), 'INCOMPLETE_RETIREMENT_INVENTORY')
    # This first integration uses one protected execution repository. Source
    # repositories can differ; trust in the account roots must match execution.
    rm.require(all(v['execution']['repository'] == execution['repository'] for v in applications.values()),
               'ONE_PROTECTED_EXECUTION_REPOSITORY_REQUIRED')
    selected.update(applications=applications, retirement=deepcopy(policy), workflow_ref=expected)
    specs = jobs.load(selected, root, foundation=True)
    for spec in specs:
        spec['policy'] = {'mode': 'DRAINED'}  # Never inherit FIRST_INSTALL for retirement.
    selected['job_targets'] = specs
    inventory_policy = foundation.registry(read('job-fencing/targets.json'))[identifier]
    inventory = fencing.inventory(dict(selected, operator=inventory_policy))
    selected['writer_inventory'] = inventory
    normal_roles, subjects = set(), {selected['operator']['environment'].replace(':', '%3A').lower(), selected['coordinator']['environment'].replace(':', '%3A').lower()}
    for value in [target, *applications.values()]:
        normal_roles.update(value['execution'][k] for k in ('plan_role_arn', 'apply_role_arn'))
        normal_roles.update(value['artifacts'][k] for k in ('upload_role_arn', 'download_role_arn'))
        subjects.update(value['execution'][k].replace(':', '%3A').lower() for k in ('plan_environment', 'apply_environment'))
    normal_roles.update([target['coordination']['coordinator_role_arn'], selected['operator']['role_arn']])
    # Bind registrations to the account modules' generated retirement identities.
    # A retained administrator/fencer cannot be substituted as a planning role.
    for name, target_value in [(identifier, target), *applications.items()]:
        is_foundation = name == identifier
        value = policy['foundation'] if is_foundation else policy['applications'][name]
        resource_prefix = f"{target_value['cloud_name']}-{target_value['environment']}"
        role_prefix = f"arn:{target_value['coordination']['table_arn'].split(':')[1]}:iam::{target_value['account_id']}:role/"
        component = 'foundation' if is_foundation else target_value['application_id']
        path = 'foundation-retirement' if is_foundation else 'application-deployment'
        base = f"{resource_prefix}-{component}-retire"
        transport = f"{resource_prefix}-{component}-retirement"
        rm.require(value['plan_role_arn'] == role_prefix + path + '/' + base + '-plan'
                   and value['execution_role_arn'] == role_prefix + path + '/' + base
                   and value['upload_role_arn'] == role_prefix + 'release-artifacts/' + transport + '-upload'
                   and value['download_role_arn'] == role_prefix + 'release-artifacts/' + transport + '-download',
                   'RETIREMENT_ROLE_REGISTRATION_CHANGED')
    retained = {v['arn'] for v in inventory['retained_authorities']}
    writers = {v['arn'] for v in inventory['writers']}
    roles, trust = [], []
    prefix = f"arn:{target['coordination']['table_arn'].split(':')[1]}:iam::{target['account_id']}:role/"
    for value in [policy['foundation'], *policy['applications'].values()]:
        rm.fields(value, POLICY_FIELDS, 'INVALID_RETIREMENT_AUTHORITY')
        roles += [value[k] for k in POLICY_FIELDS.split() if k.endswith('_arn')]
        trust += [value[k].replace(':', '%3A').lower() for k in ('plan_environment', 'execution_environment')]
        rm.require(all(rc.text(v) and not any(c in v for c in '*?$') for v in value.values()), 'EXACT_RETIREMENT_AUTHORITY_REQUIRED')
    rm.require(len(set(roles)) == len(roles) and all(v.startswith(prefix) for v in roles)
               and not set(roles) & (normal_roles | writers) and set(roles) <= retained
               and len(set(trust)) == len(trust) and not set(trust) & subjects, 'RETIREMENT_AUTHORITY_OVERLAP')
    return selected


def request(env):
    value = {k: env.get('LIFECYCLE_' + k.upper()) or None for k in
             ('command', 'lifecycle_id', 'workload', 'source_ref', 'operation_id', 'predecessor_operation_id', 'evidence_id')}
    command = value['command']
    rm.require(command in COMMANDS, 'UNSUPPORTED_COMMAND')
    for key in ('lifecycle_id', 'operation_id', 'predecessor_operation_id'):
        rm.require(value[key] is None or rc.is_digest(value[key]), 'INVALID_RECORD_SELECTOR')
    rm.require(command in {'status', 'begin-lifecycle'} or value['lifecycle_id'] is not None, 'LIFECYCLE_ID_REQUIRED')
    rm.require(command != 'begin-lifecycle' or value['lifecycle_id'] is None, 'BEGIN_ID_IS_DERIVED')
    if command in STEPS:
        rm.require(rc.text(value['workload']) and rc.text(value['source_ref']) and value['operation_id'] is None,
                   'STEP_SELECTORS_REQUIRED')
    else:
        rm.require(all(value[k] is None for k in ('workload', 'source_ref', 'predecessor_operation_id')), 'UNEXPECTED_STEP_SELECTORS')
    rm.require((command in {'resolve', 'cancel-before-execution'}) == (value['operation_id'] is not None), 'OPERATION_SELECTOR_CHANGED')
    rm.require((command == 'status' and value['evidence_id'] is None) or
               (command != 'status' and isinstance(value['evidence_id'], str) and
                re.fullmatch(r'[A-Za-z0-9_-]+', value['evidence_id'])), 'PROTECTED_EVIDENCE_REQUIRED')
    return value


def workload(selected, name):
    if name == selected['resolved']['id']:
        return selected['resolved']['configuration'], selected['retirement']['foundation'], 'foundation'
    rm.require(name in selected['applications'], 'UNREGISTERED_WORKLOAD')
    return selected['applications'][name], selected['retirement']['applications'][name], 'application'


def target_binding(selected, name):
    target, policy, kind = workload(selected, name)
    value = {'target_id': name, 'backend': {k: target['backend'][k] for k in ('bucket', 'key', 'region', 'workspace')},
             'executor': {'repository': target['execution']['repository'], 'workflow_ref': selected['workflow_ref'],
                          'job': 'execute', 'role_arn': policy['execution_role_arn']},
             'artifact_prefix': 'foundation-retirement-plans/' if kind == 'foundation' else
                                f"application-retirement-plans/{target['application_id']}/"}
    if kind == 'application':
        spec = next(v for v in selected['job_targets'] if v['target_id'] == name)
        value.update(application_id=target['application_id'], tables={k: v['table_arn'] for k, v in spec['tables'].items()})
    return value


def intent(selected, execution, table_id, approval):
    return {'schema_version': 1, 'scope': operator.context(selected, ()).scope, 'table_id': table_id,
            'configuration_revision': execution['commit_sha'],
            'request': {k: execution[k] for k in ('repository', 'run_id', 'run_attempt')}, 'approval': approval,
            'storage': {'bucket': selected['resolved']['configuration']['artifacts']['bucket'], 'prefix': operator.EVIDENCE_PREFIX},
            'foundation': target_binding(selected, selected['resolved']['id']),
            'applications': {k: target_binding(selected, k) for k in selected['applications']}}


def read_reference(s3, reference, bucket):
    # Fetch only exact object versions in the protected artifact bucket; never
    # arbitrary URLs, current versions, or a caller-selected endpoint.
    records.reference(reference, {'bucket': bucket, 'prefix': ''})
    parsed = urlsplit(reference['uri'])
    version = parse_qs(parsed.query)['versionId'][0]
    result = s3.get_object(Bucket=bucket, Key=unquote(parsed.path.lstrip('/')), VersionId=version)
    body = result['Body'].read(rm.MAX_BUNDLE_BYTES + 1)
    rm.require(result.get('VersionId') == version and len(body) <= rm.MAX_BUNDLE_BYTES
               and rm.sha256(body) == reference['sha256'], 'RETAINED_EVIDENCE_CHANGED')
    return body


def evidence(root, req):
    if req['evidence_id'] is None:
        return None
    path = root / '.github/lifecycle/evidence' / (req['evidence_id'] + '.json')
    rm.require(path.resolve().is_relative_to(root.resolve()), 'EVIDENCE_PATH_CHANGED')
    return rm.json_bytes(plan.regular_bytes(path))


def validate_evidence(selected, execution, req, snap, table, value, now):
    if req['command'] == 'status':
        rm.require(value is None, 'STATUS_EVIDENCE_FORBIDDEN')
        return
    rm.fields(value, 'schema_version scope table_id request snapshot_sha256 attestor_user_id valid_until assessment references',
              'INVALID_LIFECYCLE_EVIDENCE')
    rm.require(value['schema_version'] == 1 and value['scope'] == operator.context(selected, ()).scope
               and value['table_id'] == table['table_id'] and value['request'] == req
               and value['snapshot_sha256'] == rc.digest(snap), 'EVIDENCE_SCOPE_CHANGED')
    rm.require(value['attestor_user_id'] == execution['actor_id'] and execution['actor_id'] in selected['operator']['authorized_user_ids'],
               'UNAUTHORIZED_ATTESTOR')
    until = datetime.fromisoformat(value['valid_until'].replace('Z', '+00:00'))
    rm.require(until.tzinfo is not None and now < until, 'EVIDENCE_EXPIRED')
    assessment = value['assessment']
    rm.require(isinstance(value['references'], list) and value['references'], 'RETAINED_REFERENCES_REQUIRED')
    for reference in value['references']:
        records.reference(reference, {'bucket': selected['resolved']['configuration']['artifacts']['bucket'], 'prefix': ''})
        key = unquote(urlsplit(reference['uri']).path.lstrip('/'))
        rm.require(key.startswith(('operator-evidence/', f"job-fencing-evidence/{selected['resolved']['configuration']['environment']}/")),
                   'UNAPPROVED_SUPPORTING_EVIDENCE_PREFIX')
    command = req['command']
    if command in STEPS | {'begin-lifecycle', 'resolve'}:
        rm.require(assessment.get('writers_fenced') is True and assessment.get('effective_quiescence_established') is True
                   and assessment.get('writer_inventory_sha256') == rc.digest(selected['writer_inventory'])
                   and rc.text(assessment.get('quiescence_assessment')), 'QUIESCENCE_NOT_REVIEWED')
    if command in STEPS:
        rm.require(isinstance(assessment.get('applications'), dict), 'APPLICATION_PREREQUISITES_REQUIRED')
        if any(v.get('mode') == 'ABSENT' for v in assessment['applications'].values()):
            rm.require(assessment.get('absence_verified') is True and rc.text(assessment.get('absence_assessment')),
                       'EXPLICIT_ABSENCE_ASSESSMENT_REQUIRED')
    elif command == 'resolve':
        rm.require(all(assessment.get(k) is True for k in ('executor_fenced', 'effects_reconciled', 'fence_maintained'))
                   and assessment.get('disposition') in {'VERIFIED_COMPLETED', 'RETRY_REQUIRED'}, 'RECOVERY_NOT_REVIEWED')
    elif command in {'cancel-lifecycle', 'complete-lifecycle'}:
        rm.require(assessment.get('fence_maintained') is True and rc.text(assessment.get('retained_assets_and_state_handoff')),
                   'CLOSEOUT_HANDOFF_REQUIRED')
    elif command == 'cancel-before-execution':
        rm.require(rc.text(assessment.get('reason')), 'CANCELLATION_REASON_REQUIRED')


def controller(selected, store, intent_value, *, commands=(), binding=None, verified=None, expected=None, dynamodb=None):
    context = operator.context(selected, commands, lifecycle_binding=intent_value, binding=binding, evidence=verified,
                               expected_snapshot_sha256=expected)
    live = [spec for spec in selected['job_targets'] if binding and spec['target_id'] in
            {v['target_id'] for v in binding['jobs']}]
    return rc.Coordinator(store, context, lambda _: None, table_identity_reader=store.identity,
                          job_reader=jobs.condition_reader(live, dynamodb, context.scope) if dynamodb else None)


def inspect(selected, execution, req, source, value, store, s3, dynamodb, now):
    table = store.identity()
    rm.require(table['restored'] is False, 'COORDINATION_HISTORY_CHANGED')
    first = store.read(['ENVIRONMENT'])[0]
    rc.Coordinator(store, operator.context(selected, ()), lambda _: None)._environment(first)
    lid = req['lifecycle_id'] or first.get('active_lifecycle_id')
    frozen = None
    if req['command'] == 'begin-lifecycle':
        rm.require(lid is None and first['active_operation_id'] is None, 'ENVIRONMENT_BUSY')
        snap = {'environment': first, 'lifecycle': None, 'operation': None}
    elif lid:
        life = store.read(['LIFECYCLE#' + lid])[0]
        rm.require(life is not None and life['lifecycle_id'] == lid, 'LIFECYCLE_NOT_FOUND')
        frozen = life['binding']
        expected = intent(selected, execution, table['table_id'], frozen['approval'])
        rm.require(all(frozen[k] == expected[k] for k in ('scope', 'table_id', 'storage', 'foundation', 'applications')),
                   'FROZEN_INVENTORY_CHANGED')
        approved = rm.json_bytes(read_reference(s3, frozen['approval'], frozen['storage']['bucket']))
        rm.require(approved['packet']['selection_sha256'] == rc.digest(selected), 'REGISTERED_AUTHORITY_CHANGED')
        snap = records.LifecycleCoordinator(controller(selected, store, frozen)).snapshot(req['operation_id'], intent=frozen)
    else:
        rm.require(req['command'] == 'status', 'LIFECYCLE_ID_REQUIRED')
        snap = {'environment': first, 'lifecycle': None, 'operation': None}
    validate_evidence(selected, execution, req, snap, table, value, now)
    if value:
        for ref in value['references']:
            read_reference(s3, ref, selected['resolved']['configuration']['artifacts']['bucket'])
    proofs = []
    if req['command'] in STEPS:
        rm.require(frozen is not None and source is not None, 'STEP_CONTEXT_REQUIRED')
        required = value['assessment']['applications']
        live_specs = [v for v in selected['job_targets'] if required.get(v['target_id'], {}).get('mode') == 'LIVE']
        proofs, _ = jobs.observe(live_specs, dynamodb, now=now)
    return {'schema_version': 1, 'selection_sha256': rc.digest(selected), 'execution': run_identity(execution),
            'request': req, 'table': table, 'snapshot': snap, 'source': source, 'evidence': value, 'jobs': proofs}


def run_identity(execution):
    return {k: execution[k] for k in ('repository', 'workflow_ref', 'workflow_sha', 'commit_sha', 'run_id', 'run_attempt', 'actor_id')}


def check_packet(selected, execution, req, value, packet, now):
    rm.require(packet['schema_version'] == 1 and packet['selection_sha256'] == rc.digest(selected)
               and packet['execution'] == run_identity(execution) and packet['request'] == req
               and packet['evidence'] == value, 'WORKFLOW_PACKET_CHANGED')
    validate_evidence(selected, execution, req, packet['snapshot'], packet['table'], value, now)


def approve(selected, execution, packet, candidate, s3, token, fetch=plan.github_request):
    apply.require_stage(execution, 'approve')
    if packet['request']['command'] in STEPS:
        from lifecycle_plan import check_candidate
        check_candidate(selected, packet, candidate)
        apply.observed_job(apply.github_state(execution, token, fetch), execution, 'plan', True, job_names=JOB_NAMES)
    else:
        rm.require(candidate is None, 'CONTROL_PLAN_FORBIDDEN')
    review = operator.approval(selected, execution, {'packet': packet, 'candidate': candidate}, token, fetch,
                              job_names={'inspect': JOB_NAMES['inspect'], 'mutate': JOB_NAMES['approve']})
    document = {'packet': packet, 'candidate': candidate, 'review': review}
    reference = operator.retain(selected, execution, 'lifecycle-decision', document, s3)
    return {'reference': reference, 'document': document}


def bind_step(selected, execution, packet, approved):
    req, life = packet['request'], packet['snapshot']['lifecycle']
    target, _, kind = workload(selected, req['workload'])
    registered = target_binding(selected, req['workload'])
    return {'schema_version': 3, 'scope': operator.context(selected, ()).scope, 'kind': kind,
            'mode': 'apply' if req['command'] == 'prepare' else 'destroy', 'target_id': req['workload'],
            'backend': registered['backend'], 'executor': {**{k: execution[k] for k in ('repository', 'workflow_ref', 'workflow_sha', 'run_id', 'run_attempt')}, 'job': 'execute'},
            'source_revision': packet['source']['revision'], 'approval': approved['reference'],
            'artifact': approved['document']['candidate']['artifact'], 'foundation': None, 'jobs': packet['jobs'],
            'lifecycle': {'id': life['lifecycle_id'], 'binding_sha256': life['binding_sha256'], 'action': req['command'],
                          'role_arn': registered['executor']['role_arn'], 'predecessor': req['predecessor_operation_id'],
                          'preconditions': {'reference': approved['reference'], 'valid_until': packet['evidence']['valid_until'],
                             'writers_fenced': True, 'effective_quiescence_established': True,
                             'applications': packet['evidence']['assessment']['applications']}}}


def admit(selected, execution, packet, approved, store, s3, dynamodb, token, fetch=plan.github_request):
    apply.require_stage(execution, 'admit')
    req = packet['request']
    rm.require(approved['document']['packet'] == packet, 'APPROVED_PACKET_CHANGED')
    bucket = selected['resolved']['configuration']['artifacts']['bucket']
    rm.require(rm.json_bytes(read_reference(s3, approved['reference'], bucket)) == approved['document'], 'APPROVAL_VERSION_CHANGED')
    current = operator.approval(selected, execution, {'packet': packet, 'candidate': approved['document']['candidate']}, token, fetch,
                                job_names={'inspect': JOB_NAMES['inspect'], 'mutate': JOB_NAMES['approve']})
    rm.require(current == approved['document']['review'], 'APPROVAL_CHANGED')
    apply.observed_job(apply.github_state(execution, token, fetch), execution, 'approve', True, job_names=JOB_NAMES)
    fresh = inspect(selected, execution, req, packet['source'], packet['evidence'], store, s3, dynamodb, datetime.now(timezone.utc))
    rm.require(fresh == packet, 'REVIEWED_SNAPSHOT_CHANGED')
    if req['command'] in STEPS:
        from lifecycle_plan import verify_candidate
        verify_candidate(selected, packet, approved['document']['candidate'], s3)
        binding = bind_step(selected, execution, packet, approved)
        frozen = packet['snapshot']['lifecycle']['binding']
        c = controller(selected, store, frozen, commands={'reserve', 'claim-execution'}, binding=binding, dynamodb=dynamodb)
        result = c.execute('reserve', binding=binding)
        rm.require(result['status'] == 'COMMITTED', 'RESERVATION_NOT_FRESH')
        result = c.execute('claim-execution', binding=binding)
        rm.require(result['status'] == 'EXECUTION_GRANTED' and result['execution_allowed'] is True, 'EXECUTION_NOT_FRESH')
        return {'binding': binding, 'grant': result}
    return control(selected, execution, packet, approved, store)


def control(selected, execution, packet, approved, store):
    req, snap, ref = packet['request'], packet['snapshot'], approved['reference']
    command = req['command']
    rm.require(command in COMMANDS - STEPS - {'status'}, 'CONTROL_COMMAND_REQUIRED')
    frozen = (intent(selected, execution, packet['table']['table_id'], ref) if command == 'begin-lifecycle'
              else snap['lifecycle']['binding'])
    binding = snap['operation']['binding'] if snap['operation'] else None
    verified = None
    if command == 'resolve':
        op, assessment = snap['operation'], packet['evidence']['assessment']
        verified = {'kind': 'recovery', 'reference': ref, 'operation_id': op['operation_id'],
                    'binding_sha256': op['binding_sha256'], 'execution_claim_id': op['execution_claim_id'],
                    'retirement_disposition': assessment.get('retirement_disposition'),
                    **{k: assessment[k] for k in ('executor_fenced', 'effects_reconciled', 'fence_maintained', 'disposition')}}
    elif command in {'cancel-lifecycle', 'complete-lifecycle'}:
        verified = {'kind': command, 'reference': ref, 'lifecycle_id': snap['lifecycle']['lifecycle_id'],
                    'binding_sha256': snap['lifecycle']['binding_sha256'], 'acceptance': 'PASSED'}
    c = controller(selected, store, frozen, commands={command}, binding=binding, verified=verified, expected=rc.digest(snap))
    return c.execute(command, binding=binding, evidence=verified, identifier=req['operation_id'])


def check_grant(execution, handoff):
    binding, grant = handoff['binding'], handoff['grant']
    rm.require(binding['executor'] == {**{k: execution[k] for k in ('repository', 'workflow_ref', 'workflow_sha', 'run_id', 'run_attempt')}, 'job': 'execute'}
               and grant['status'] == 'EXECUTION_GRANTED' and grant['execution_allowed'] is True
               and grant['operation_id'] == rc.operation_id(binding) and grant['binding_sha256'] == rc.digest(binding)
               and rc.text(grant['execution_claim_id']), 'FRESH_EXECUTION_GRANT_REQUIRED')


def record(selected, execution, handoff, reported, store, s3, token, fetch=plan.github_request):
    apply.require_stage(execution, 'record')
    check_grant(execution, handoff)
    listing = apply.github_state(execution, token, fetch)
    apply.observed_job(listing, execution, 'admit', True, job_names=JOB_NAMES)
    job = apply.observed_job(listing, execution, 'execute', job_names=JOB_NAMES)
    binding, grant = handoff['binding'], handoff['grant']
    observed = records.LifecycleCoordinator(controller(selected, store, None)).snapshot(grant['operation_id'])
    rm.require(observed['operation']['binding'] == binding and observed['operation']['execution_claim_id'] == grant['execution_claim_id'],
               'ACTIVE_EXECUTION_CHANGED')
    accepted = (job['status'] == 'completed' and job['conclusion'] == 'success' and reported is not None
                and reported.get('operation_id') == grant['operation_id'] and reported.get('execution_claim_id') == grant['execution_claim_id']
                and reported.get('binding_sha256') == grant['binding_sha256'] and reported.get('acceptance') == 'PASSED'
                and type(reported.get('terraform_exit_code')) is int and reported['terraform_exit_code'] == 0)
    ref = operator.retain(selected, execution, 'lifecycle-outcome', {'binding_sha256': rc.digest(binding), 'job_id': job['id'],
                          'reported': reported, 'accepted': accepted}, s3)
    disposition = 'PREPARED' if binding['mode'] == 'apply' else 'RETIRED'
    if binding['kind'] == 'application' and binding['lifecycle']['preconditions']['applications'][binding['target_id']]['mode'] == 'ABSENT':
        disposition = 'VERIFIED_ABSENT'
    value = {'kind': 'execution', 'reference': ref, 'operation_id': grant['operation_id'], 'binding_sha256': rc.digest(binding),
             'execution_claim_id': grant['execution_claim_id'], 'executor': binding['executor'],
             'execution_status': 'COMPLETED' if accepted else 'UNKNOWN', 'terraform_exit_code': 0 if accepted else None,
             'acceptance': 'PASSED' if accepted else 'UNKNOWN', 'retirement_disposition': disposition if accepted else None}
    c = controller(selected, store, observed['lifecycle']['binding'], commands={'record-outcome'}, binding=binding, verified=value)
    return c.execute('record-outcome', binding=binding, evidence=value, execution_claim_id=grant['execution_claim_id'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('stage', choices=('select', 'source', 'inspect', 'packages', 'plan', 'publish', 'approve', 'admit', 'fetch', 'execute', 'record'))
    stage = parser.parse_args().stage
    env = os.environ
    try:
        execution = plan.identity(env)
        execution['actor_id'] = int(env['GITHUB_ACTOR_ID'])
        selected = selection(ROOT, env['RELEASE_TARGET'], execution)
        req = request(env)
        target = selected['resolved']['configuration']
        step = req['command'] in STEPS
        chosen, policy, kind = workload(selected, req['workload']) if step else (None, None, None)
        if stage == 'select':
            plan.emit('selected', selected, env)
            plan.emit('authority', policy, env)
            plan.emit('workload', chosen, env)
            if chosen:
                owner, name = chosen['source']['repository'].split('/')
                plan.emit('source_owner', owner, env)
                plan.emit('source_name', name, env)
            read = jobs.status_policy(selected)
            read['Statement'][1]['NotAction'].append('s3:GetObjectVersion')
            plan.emit('read_policy', read, env)
            return 0
        expected_stage = {'source': 'resolve', 'inspect': 'inspect', 'packages': 'plan', 'plan': 'plan', 'publish': 'plan',
                          'approve': 'approve', 'admit': 'admit', 'fetch': 'execute', 'execute': 'execute', 'record': 'record'}
        apply.require_stage(execution, expected_stage[stage])
        token = env.get('RELEASE_GITHUB_TOKEN', '')
        if stage == 'source':
            source = None
            if step:
                rm.require(req['source_ref'] in chosen['source']['allowed_refs'], 'SOURCE_REF_NOT_APPROVED')
                source = plan.resolve_source({'resolved': {'configuration': chosen}, 'source_ref': req['source_ref']}, env['SOURCE_READ_TOKEN'])
                if kind == 'foundation':
                    rm.require(source['revision'] == execution['commit_sha'], 'FOUNDATION_SOURCE_MUST_MATCH_DISPATCH')
            plan.emit('source', source, env)
            return 0
        from lifecycle_plan import run_plan, publish, verify_candidate, run_execute
        read_json = lambda name: rc.read_json(env[name]) if env.get(name) else None
        packet, source = read_json('LIFECYCLE_PACKET'), read_json('LIFECYCLE_SOURCE')
        value = evidence(ROOT, req)
        work = Path(env['RUNNER_TEMP']) / ('lifecycle-' + execution['run_id'] + '-1')
        checkout = ROOT.parent / 'workload'
        if stage == 'packages':
            if kind == 'foundation' and req['command'] == 'prepare':
                # Package construction receives no AWS/GitHub credentials.
                foundation.prepare_packages({'resolved': {'configuration': chosen, 'id': req['workload'], 'sha256': rc.digest(chosen)}},
                                            execution, checkout, work.with_name(work.name + '-packages'))
            return 0
        role = {'inspect': target['coordination']['coordinator_role_arn'], 'admit': target['coordination']['coordinator_role_arn'],
                'approve': selected['operator']['role_arn'], 'record': selected['operator']['role_arn']}.get(stage)
        if stage in {'plan', 'publish', 'fetch', 'execute'}:
            rm.require(step, 'STEP_REQUIRED')
            role = policy[{'plan': 'plan_role_arn', 'publish': 'upload_role_arn', 'fetch': 'download_role_arn', 'execute': 'execution_role_arn'}[stage]]
        client = plan.aws_session(env, target['region'], role)
        if stage == 'inspect':
            result = inspect(selected, execution, req, source, value, rc.DynamoStore(client('dynamodb'), target['coordination']['table_arn']),
                             client('s3'), client('dynamodb'), datetime.now(timezone.utc))
            plan.emit('packet', result, env)
            # The status digest is used to author the next protected attestation.
            print('Lifecycle snapshot SHA256: ' + rc.digest(result['snapshot']))
            if result['snapshot']['lifecycle']:
                print('Lifecycle ID: ' + result['snapshot']['lifecycle']['lifecycle_id'])
            return 0
        if stage != 'record':
            check_packet(selected, execution, req, value, packet, datetime.now(timezone.utc))
        else:
            rm.require(packet['execution'] == run_identity(execution) and packet['request'] == req
                       and packet['selection_sha256'] == rc.digest(selected), 'OUTCOME_PACKET_CHANGED')
        if stage == 'plan':
            run_plan(selected, packet, checkout, work, env)
            return 0
        if stage == 'publish':
            candidate = publish(selected, packet, work, client('s3'))
            plan.emit('candidate', candidate, env)
            artifact = candidate['artifact']
            print('Review saved plan version: ' + rc.canonical(artifact).decode())
            return 0
        candidate, approved, handoff = (read_json(k) for k in ('LIFECYCLE_CANDIDATE', 'LIFECYCLE_APPROVED', 'LIFECYCLE_HANDOFF'))
        if stage == 'approve':
            plan.emit('approved', approve(selected, execution, packet, candidate, client('s3'), token), env)
        elif stage == 'admit':
            result = admit(selected, execution, packet, approved, rc.DynamoStore(client('dynamodb'), target['coordination']['table_arn']),
                           client('s3'), client('dynamodb'), token)
            plan.emit('handoff', result, env)
            decision = result['grant'] if step else result
            print('Lifecycle decision: ' + rc.canonical({k: decision.get(k) for k in ('status', 'lifecycle_id', 'operation_id')}).decode())
            if not step:
                rm.require(result['status'] == 'COMMITTED', 'CONTROL_TRANSITION_NOT_ACKNOWLEDGED')
        elif stage in {'fetch', 'execute'}:
            check_grant(execution, handoff)
            apply.observed_job(apply.github_state(execution, token), execution, 'admit', True, job_names=JOB_NAMES)
            rm.require(handoff['binding'] == bind_step(selected, execution, packet, approved), 'EXECUTION_BINDING_CHANGED')
            if stage == 'fetch':
                raw = verify_candidate(selected, packet, candidate, client('s3'))
                work.mkdir(mode=0o700)
                plan.write_private(work / 'plan.zip', raw)
            else:
                result = run_execute(selected, packet, execution, handoff, candidate, checkout, work, env)
                plan.emit('outcome', result, env)
                rm.require(result['acceptance'] == 'PASSED', 'EXECUTION_REQUIRES_RECOVERY')
        else:
            result = record(selected, execution, handoff, read_json('LIFECYCLE_OUTCOME'),
                            rc.DynamoStore(client('dynamodb'), target['coordination']['table_arn']), client('s3'), token)
            plan.emit('result', result, env)
            print('Lifecycle result: ' + rc.canonical({k: result.get(k) for k in ('status', 'lifecycle_id', 'operation_id', 'state')}).decode())
            rm.require(result['status'] in {'COMMITTED', 'ALREADY_RECORDED'} and result.get('state') == 'COMPLETED',
                       'OUTCOME_REQUIRES_RECOVERY')
        return 0
    except Exception:
        print('Lifecycle step failed; inspect retained evidence and ownership before a fresh dispatch. No automatic retry or unlock.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())

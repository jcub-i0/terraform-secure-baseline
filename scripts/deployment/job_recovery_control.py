#!/usr/bin/env python3
"""Protected recovery adapter; AWS jobs remain disabled pending qualification.

Source objects are reviewed, version-pinned evidence in protected storage. This
adapter checks their bindings and approval, not the truth of external fencing.
"""
import argparse
from copy import deepcopy
from datetime import datetime, timezone
import os
from pathlib import Path
import re
from urllib.parse import quote

import application_release_apply as apply
import application_release_plan as plan
import broker_artifact as artifact
import foundation_release as foundation
import job_admission as gates
import job_recovery as core
import release_coordinator as rc
import release_manifest as rm
import release_operator as operator

ROOT = Path(__file__).resolve().parents[2]
CONFIG = '.github/job-recovery'
JOB_NAMES = {'inspect': 'Inspect job-recovery decision', 'mutate': 'Approve and execute job-recovery decision'}
MAX_SOURCE_BYTES = 1024 * 1024


def select_target(raw, applications, coordinators, other_registries, identifier, execution):
    registry = foundation.registry(raw)
    policy = deepcopy(registry[identifier])
    policy.setdefault('require_independent_operator_approval', True)
    rm.fields(policy, 'inspection_environment inspection_role_arn environment role_arn gate_cmk_arn ledger_cmk_arn cluster_arn authorized_user_ids require_independent_operator_approval qualification', 'INVALID_RECOVERY_POLICY')
    rm.require(type(policy['require_independent_operator_approval']) is bool and policy['authorized_user_ids']
               and all(rc.integer(v, 1) for v in policy['authorized_user_ids']), 'INVALID_RECOVERY_APPROVAL_POLICY')
    resolved = rm.resolve_target(applications, origin={'repository': execution['repository'], 'revision': execution['commit_sha']}, target_id=identifier, mode='apply')
    target = resolved['configuration']
    ref = target['execution']['workflow_ref'].split('@', 1)[1]
    rm.require(execution['repository'] == target['execution']['repository'] and execution['ref'] == ref
               and execution['workflow_ref'] == f"{execution['repository']}/.github/workflows/job-recovery.yml@{ref}"
               and execution['workflow_sha'] == execution['commit_sha'] and execution['run_attempt'] == 1, 'RECOVERY_WORKFLOW_CHANGED')
    coordinator = rm.json_bytes(coordinators)[target['coordination']['table_arn']]
    rm.fields(coordinator, 'environment cmk_arn', 'INVALID_COORDINATOR_CONFIGURATION')
    subjects = {v['environment'].lower().replace(':', '%3a') for v in rm.json_bytes(coordinators).values()}
    for raw_registry in [applications, *other_registries]:
        for entry in foundation.registry(raw_registry).values():
            if 'execution' in entry:
                if entry['execution']['repository'].lower() == execution['repository'].lower():
                    subjects.update(entry['execution'][k].lower().replace(':', '%3a') for k in ('plan_environment', 'apply_environment'))
            else:
                subjects.update(entry[k].lower().replace(':', '%3a') for k in ('environment', 'publisher_environment') if k in entry)
    recovery_subjects = [entry[k].lower().replace(':', '%3a') for entry in registry.values() for k in ('inspection_environment', 'environment')]
    rm.require(len(recovery_subjects) == len(set(recovery_subjects)) and not subjects.intersection(recovery_subjects), 'SHARED_RECOVERY_AUTHORITY')
    partition = target['coordination']['table_arn'].split(':')[1]
    name = f"{target['cloud_name']}-{target['environment']}-{target['application_id']}"
    iam = f"arn:{partition}:iam::{target['account_id']}:role/job-recovery/{name}-job-recovery-"
    ddb = f"arn:{partition}:dynamodb:{target['region']}:{target['account_id']}:table/"
    kms = f"arn:{partition}:kms:{target['region']}:{target['account_id']}:key/"
    ecs = f"arn:{partition}:ecs:{target['region']}:{target['account_id']}:cluster/"
    rm.require(policy['inspection_role_arn'] == iam + 'inspect' and policy['role_arn'] == iam + 'mutate'
               and all(rc.text(policy[k]) and not any(c in policy[k] for c in '*?$') for k in ('inspection_environment', 'environment', 'cluster_arn'))
               and policy['cluster_arn'].startswith(ecs) and len(policy['cluster_arn']) > len(ecs)
               and all(rc.text(k) and k.startswith(kms) and len(k) > len(kms) and not any(c in k for c in '*?$')
                       for k in (policy['gate_cmk_arn'], policy['ledger_cmk_arn'], coordinator['cmk_arn'])), 'RECOVERY_SCOPE_CHANGED')
    # A qualification reference must be added through protected configuration;
    # an empty registry is shipped and creates no operational registration.
    gates.reference(policy['qualification'])
    return {'resolved': resolved, 'coordinator': coordinator, 'operator': policy,
            'tables': {'gate': {'table_arn': ddb + name + '-job-admission-gate', 'cmk_arn': policy['gate_cmk_arn']},
                       'ledger': {'table_arn': ddb + name + '-job-execution-ledger', 'cmk_arn': policy['ledger_cmk_arn']},
                       'coordination': {'table_arn': target['coordination']['table_arn'], 'cmk_arn': coordinator['cmk_arn']}}}


def request(command, identifier, evidence_id, cursor=None):
    rm.require(command in core.COMMANDS, 'UNSUPPORTED_COMMAND')
    if identifier is not None:
        core.request_key(identifier)
    if command == 'status':
        rm.require(evidence_id is None and (identifier is None or cursor is None), 'INVALID_STATUS_SELECTION')
    else:
        rm.require(identifier is not None and cursor is None and isinstance(evidence_id, str)
                   and re.fullmatch(r'[A-Za-z0-9_-]+', evidence_id), 'RECOVERY_EVIDENCE_REQUIRED')


def table_identities(selected, dynamodb):
    tables = {}
    for name, expected in selected['tables'].items():
        table = dynamodb.describe_table(TableName=expected['table_arn'])['Table']
        rm.require(table['TableArn'] == expected['table_arn'] and table['TableStatus'] == 'ACTIVE' and rc.text(table['TableId'])
                   and table['SSEDescription']['KMSMasterKeyArn'] == expected['cmk_arn'] and not table.get('RestoreSummary'), 'TABLE_IDENTITY_UNAVAILABLE')
        tables[name] = {'table_arn': table['TableArn'], 'table_id': table['TableId']}
    return tables


def session_policy(command, *, mutation=False):
    # Roles enforce exact resources; session policy further removes unused writes.
    actions = ['dynamodb:GetItem', 'dynamodb:DescribeTable', 'kms:Decrypt', 'kms:DescribeKey', 's3:GetObjectVersion', 'ecs:DescribeTasks']
    if not mutation and command == 'status':
        actions += ['dynamodb:Scan', 'ecs:ListTasks']
    if mutation:
        rm.require(command != 'status', 'STATUS_CANNOT_MUTATE')
        actions += ['dynamodb:UpdateItem', 'dynamodb:ConditionCheckItem', 's3:PutObject', 'kms:GenerateDataKey']
        if command == 'record-launch':
            actions += ['dynamodb:PutItem']
    return {'Version': '2012-10-17', 'Statement': [{'Effect': 'Allow', 'Action': actions, 'Resource': '*'}]}


def source_reference(selected, value):
    rm.fields(value, 'bucket key version_id sha256', 'INVALID_SOURCE_REFERENCE')
    target = selected['resolved']['configuration']
    prefix = f"job-recovery-evidence/{target['application_id']}/sources/"
    rm.require(value['bucket'] == target['artifacts']['bucket'] and rc.text(value['key']) and value['key'].startswith(prefix)
               and not any(c in value['key'] for c in '*?$') and rc.text(value['version_id']) and value['version_id'] != 'null'
               and rc.is_digest(value['sha256']), 'UNAPPROVED_SOURCE_LOCATION')


def read_source(selected, reference, s3):
    source_reference(selected, reference)
    response = s3.get_object(Bucket=reference['bucket'], Key=reference['key'], VersionId=reference['version_id'])
    stream = response['Body']
    try:
        body = stream.read(MAX_SOURCE_BYTES + 1)
    finally:
        stream.close()
    storage = selected['resolved']['configuration']['artifacts']
    rm.require(len(body) <= MAX_SOURCE_BYTES and response.get('VersionId') == reference['version_id']
               and response.get('ServerSideEncryption') == 'aws:kms' and response.get('SSEKMSKeyId') == storage['kms_key_id']
               and rm.sha256(body) == reference['sha256'], 'SOURCE_VERSION_CHANGED')
    return rm.json_bytes(body)


def evidence_valid(selected, execution, command, identifier, tables, snapshot, evidence, now):
    rm.fields(evidence, 'schema_version scope tables command request_pk expected_snapshot_sha256 closure_id attestor_user_id valid_until qualification source references', 'INVALID_RECOVERY_EVIDENCE')
    rm.require(type(evidence['schema_version']) is int and evidence['schema_version'] == 1
               and evidence['scope'] == gates.scope(selected['resolved']['configuration']) and evidence['tables'] == tables
               and evidence['command'] == command and evidence['request_pk'] == identifier
               and evidence['expected_snapshot_sha256'] == rc.digest(snapshot)
               and evidence['closure_id'] == snapshot['gate']['closure']['id'], 'RECOVERY_EVIDENCE_CHANGED')
    rm.require(type(evidence['attestor_user_id']) is int and evidence['attestor_user_id'] == execution['actor_id']
               and execution['actor_id'] in selected['operator']['authorized_user_ids'], 'UNAUTHORIZED_ATTESTOR')
    expires = datetime.fromisoformat(evidence['valid_until'].replace('Z', '+00:00'))
    rm.require(expires.tzinfo is not None and now < expires, 'RECOVERY_EVIDENCE_EXPIRED')
    rm.require(evidence['qualification'] == selected['operator']['qualification'], 'UNQUALIFIED_EVIDENCE_PROFILE')
    rm.require(isinstance(evidence['references'], list) and evidence['references'], 'SUPPORTING_REFERENCES_REQUIRED')
    for ref in evidence['references']:
        gates.reference(ref)
    if command == 'cancel-unclaimed':
        rm.require(evidence['source'] is None, 'UNCLAIMED_REQUIRES_NO_EXTERNAL_OUTCOME')
    else:
        source_reference(selected, evidence['source'])


def observe_source(selected, command, snapshot, evidence, s3, ecs):
    if command == 'cancel-unclaimed':
        return None
    source = read_source(selected, evidence['source'], s3)
    item = snapshot['request']
    core.evidence_binding(source, item, selected['resolved']['configuration'])
    rm.require(type(source['schema_version']) is int and source['schema_version'] == 1
               and source['qualification'] == selected['operator']['qualification'], 'SOURCE_PROVENANCE_CHANGED')
    if command in {'record-launch', 'resolve-no-launch'}:
        # Concrete evidence references are mandatory for both executor termination
        # and the original dispatch outcome. This workflow does not establish a
        # fence itself; the qualified platform procedure and reviewer do so.
        rm.fields(source['fence'], 'owner_invocation_id dispatch_id executor_termination dispatch_resolution', 'INVALID_FENCE_EVIDENCE')
        rm.require(source['fence']['owner_invocation_id'] == item['owner_invocation_id']
                   and source['fence']['dispatch_id'] == item['dispatch_id'], 'FENCE_ATTEMPT_CHANGED')
        gates.reference(source['fence']['executor_termination'])
        gates.reference(source['fence']['dispatch_resolution'])
    launch = rc.read_json(item['run_task_request_json'])
    rm.require(launch['cluster'] == selected['operator']['cluster_arn'], 'UNAPPROVED_CLUSTER')
    live = None
    if command == 'record-launch':
        tasks = source['response']['tasks']
        rm.require(len(tasks) == 1, 'AMBIGUOUS_TASK_SET')
        arn = tasks[0]['taskArn']
    elif command == 'record-stopped':
        arn = item['task_arn']
    else:
        return core.observation(command, item, source)
    response = ecs.describe_tasks(cluster=launch['cluster'], tasks=[arn])
    rm.require(response.get('ResponseMetadata', {}).get('HTTPStatusCode') == 200, 'TASK_OBSERVATION_UNAVAILABLE')
    if response.get('tasks'):
        rm.require(len(response['tasks']) == 1 and not response.get('failures'), 'AMBIGUOUS_TASK_OBSERVATION')
        live = response['tasks'][0]
    else:
        # Evicted history can use the reviewed, positively bound retained observation.
        # Network/API failures and arbitrary failures are never an absence proof.
        rm.require(response.get('failures') == [{'arn': arn, 'reason': 'MISSING'}], 'TASK_OBSERVATION_UNAVAILABLE')
        if command == 'record-launch':
            live = source['response']['tasks'][0]
    return core.observation(command, item, source, live)


def candidate(selected, execution, command, identifier, evidence_id, tables, snapshot, evidence, now, observed):
    core.validate_snapshot(snapshot, selected['resolved']['configuration'], tables, mutation=True)
    evidence_valid(selected, execution, command, identifier, tables, snapshot, evidence, now)
    # Validate transaction before presenting it for review, without submitting it.
    placeholder = {'command': command, 'decision_id': '0'*64, 'reference': evidence['references'][0]}
    core.transition(command, snapshot, selected['resolved']['configuration'], tables, placeholder, observed)
    return {'schema_version': 1, 'execution_allowed': False, 'target_id': selected['resolved']['id'], 'selection_sha256': rc.digest(selected),
            'command': command, 'request_pk': identifier, 'attempt_id': snapshot['request']['attempt_id'], 'tables': tables,
            'snapshot_sha256': rc.digest(snapshot), 'gate_sha256': rc.digest(snapshot['gate']), 'closure_id': snapshot['gate']['closure']['id'],
            'evidence_id': evidence_id, 'evidence_sha256': rc.digest(evidence),
            'outcome_sha256': rc.digest(observation_value(observed)),
            'execution': {k: execution[k] for k in ('repository', 'workflow_ref', 'workflow_sha', 'commit_sha', 'run_id', 'run_attempt', 'actor_id')}}


def observation_value(value):
    if isinstance(value, core.LaunchObservation):
        return dict(value.__dict__, outcome=value.outcome.value)
    return value


def retain(selected, execution, name, value, s3):
    target = selected['resolved']['configuration']
    key = f"job-recovery-evidence/{target['application_id']}/decisions/{execution['run_id']}/1/{name}.json"
    version = artifact.put_version(s3, target['artifacts'], key, rc.canonical(value), 'application/json')
    return {'uri': f"s3://{version['bucket']}/{version['key']}?versionId={quote(version['version_id'], safe='')}", 'sha256': version['sha256']}


def mutate(selected, execution, command, identifier, evidence_id, packet, evidence, dynamodb, s3, ecs, token,
           fetch=plan.github_request, clock=lambda: datetime.now(timezone.utc), store_factory=core.DynamoStore):
    apply.require_stage(execution, 'mutate')
    request(command, identifier, evidence_id)
    rm.require(command != 'status', 'STATUS_CANNOT_MUTATE')
    tables = table_identities(selected, dynamodb)
    store = store_factory(dynamodb, selected['resolved']['configuration'], tables)
    snapshot = store.read(command, identifier)
    observed = observe_source(selected, command, snapshot, evidence, s3, ecs)
    expected = candidate(selected, execution, command, identifier, evidence_id, tables, snapshot, evidence, clock(), observed)
    rm.require(rc.canonical(expected) == rc.canonical(packet), 'STALE_OR_SUBSTITUTED_PACKET')
    review = operator.approval(selected, execution, packet, token, fetch, job_names=JOB_NAMES)
    retained = retain(selected, execution, 'decision', {'candidate': packet, 'approval': review, 'evidence': evidence,
                                                      'snapshot': snapshot, 'observation': observation_value(observed)}, s3)
    rm.require(table_identities(selected, dynamodb) == tables, 'TABLE_INCARNATION_CHANGED')
    evidence_valid(selected, execution, command, identifier, tables, snapshot, evidence, clock())
    context = core.TrustedContext(selected['resolved']['configuration'], tables, command, rc.digest(packet), retained, packet['snapshot_sha256'])
    result = core.execute(store, context, identifier, observed)
    receipt = {'schema_version': 1, 'execution_allowed': False, 'decision': retained, 'result': result}
    try:
        receipt['receipt_reference'] = retain(selected, execution, 'result', receipt, s3)
        receipt['receipt_retained'] = True
    except Exception:
        receipt['receipt_retained'] = False
    return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('stage', choices=('select', 'inspect', 'mutate'))
    args, env = parser.parse_args(), os.environ
    try:
        execution = plan.identity(env)
        execution['actor_id'] = int(env['GITHUB_ACTOR_ID'])
        rm.require(plan.git_head(ROOT) == execution['commit_sha'] and plan.git_clean(ROOT), 'PLATFORM_CHECKOUT_CHANGED')
        raw = lambda name: artifact.exact_file(ROOT, name)
        selected = select_target(raw(CONFIG + '/targets.json'), raw('.github/application-release/targets.json'), raw('.github/application-release/coordinators.json'),
                                 [raw(p + '/targets.json') for p in ('.github/foundation-release', '.github/release-operator', '.github/broker-artifacts', '.github/job-admission')],
                                 env['RELEASE_TARGET'], execution)
        command, identifier, evidence_id = env['RECOVERY_COMMAND'], env.get('RECOVERY_REQUEST_PK') or None, env.get('RECOVERY_EVIDENCE_ID') or None
        cursor = rc.read_json(env['RECOVERY_CURSOR']) if env.get('RECOVERY_CURSOR') else None
        request(command, identifier, evidence_id, cursor)
        evidence = rm.json_bytes(raw(CONFIG + '/evidence/' + evidence_id + '.json')) if evidence_id else None
        if args.stage == 'select':
            plan.emit('selected', selected, env)
            plan.emit('read_policy', session_policy(command), env)
            if command != 'status':
                plan.emit('mutation_policy', session_policy(command, mutation=True), env)
            return 0
        apply.require_stage(execution, args.stage)
        token = env['RELEASE_GITHUB_TOKEN']
        policy = selected['operator']
        client = plan.aws_session(env, selected['resolved']['configuration']['region'], policy['inspection_role_arn'] if args.stage == 'inspect' else policy['role_arn'])
        dynamodb, s3, ecs = client('dynamodb'), client('s3'), client('ecs')
        if args.stage == 'inspect':
            apply.github_state(execution, token)
            operator.github_actor(execution, token)
            rm.require(execution['actor_id'] in policy['authorized_user_ids'], 'UNAUTHORIZED_REQUESTER')
            tables = table_identities(selected, dynamodb)
            store = core.DynamoStore(dynamodb, selected['resolved']['configuration'], tables)
            snapshot = store.read(command, identifier)
            core.validate_snapshot(snapshot, selected['resolved']['configuration'], tables)
            if command == 'status':
                item = snapshot.get('request')
                result = {'status': 'OBSERVED', 'execution_allowed': False, 'tables': tables, 'snapshot_sha256': rc.digest(snapshot),
                          'gate_sha256': rc.digest(snapshot['gate']), 'closure': snapshot['gate']['closure'], 'accounting': snapshot['accounting'],
                          'request': {k: item[k] for k in ('pk', 'status', 'attempt_id', 'dispatch_id', 'task_arn', 'recovery_decision') if k in item} if item else None,
                          'discovery': store.discover(cursor) if identifier is None else None}
            else:
                observed = observe_source(selected, command, snapshot, evidence, s3, ecs)
                result = candidate(selected, execution, command, identifier, evidence_id, tables, snapshot, evidence, datetime.now(timezone.utc), observed)
                plan.emit('candidate', result, env)
        else:
            result = mutate(selected, execution, command, identifier, evidence_id, rc.read_json(env['RECOVERY_CANDIDATE']), evidence, dynamodb, s3, ecs, token)
            plan.emit('result', result, env)
        with Path(env['GITHUB_STEP_SUMMARY']).open('a') as summary:
            summary.write('Job recovery; no execution grant or automatic retry.\n\n```json\n' + rc.canonical(result).decode() + '\n```\n')
        return 0 if args.stage != 'mutate' or result['receipt_retained'] and result['result']['status'] in {'COMMITTED', 'ALREADY_RESOLVED'} else 1
    except Exception:
        import sys
        print('Job recovery rejected or uncertain; inspect retained evidence and records. No automatic retry or activation.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())

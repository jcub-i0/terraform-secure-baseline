#!/usr/bin/env python3
"""Protected six-command job-admission runner; AWS jobs remain disabled.

First-use, current deployment and qualification assessments are protected human
attestations. Their digests bind reviewed evidence, not the truth of AWS effects.
"""
import argparse
import base64
from copy import deepcopy
from datetime import datetime, timezone
import os
from pathlib import Path
import re
import sys

import application_release_apply as apply
import application_release_plan as plan
import broker_artifact as artifact
import foundation_release as foundation
import job_admission as control
import release_coordinator as rc
import release_manifest as rm
import release_operator as operator

ROOT = Path(__file__).resolve().parents[2]
CONFIG = '.github/job-admission'
JOB_NAMES = {'inspect': 'Inspect job-admission decision', 'mutate': 'Approve and execute job-admission decision'}


def select_target(raw, applications, coordinators, foundations, operators, publishers, identifier, execution):
    policy = deepcopy(foundation.registry(raw)[identifier])
    policy.setdefault('require_independent_operator_approval', True)
    rm.fields(policy, 'environment role_arn gate_cmk_arn ledger_cmk_arn authorized_user_ids require_independent_operator_approval', 'INVALID_CONTROLLER_POLICY')
    rm.require(type(policy['require_independent_operator_approval']) is bool and isinstance(policy['authorized_user_ids'], list)
               and policy['authorized_user_ids'] and all(rc.integer(v, 1) for v in policy['authorized_user_ids']), 'INVALID_CONTROLLER_POLICY')
    resolved = rm.resolve_target(applications, origin={'repository': execution['repository'], 'revision': execution['commit_sha']}, target_id=identifier, mode='apply')
    target = resolved['configuration']
    ref = target['execution']['workflow_ref'].split('@', 1)[1]
    rm.require(execution['repository'] == target['execution']['repository'] and execution['ref'] == ref
               and execution['workflow_ref'] == f"{execution['repository']}/.github/workflows/job-admission-control.yml@{ref}"
               and execution['workflow_sha'] == execution['commit_sha'] and execution['run_attempt'] == 1, 'CONTROLLER_WORKFLOW_CHANGED')
    coordinator = rm.json_bytes(coordinators)[target['coordination']['table_arn']]
    rm.fields(coordinator, 'environment cmk_arn', 'INVALID_COORDINATOR_CONFIGURATION')
    subjects = {coordinator['environment'].lower()}
    for collection in (foundation.registry(applications), foundation.registry(foundations)):
        for entry in collection.values():
            if entry['execution']['repository'].lower() == execution['repository'].lower():
                subjects.update(entry['execution'][k].lower() for k in ('plan_environment', 'apply_environment'))
    # Other controllers, operator and publisher Environments belong to this protected repository.
    for key, entry in foundation.registry(raw).items():
        if key != identifier:
            subjects.add(entry['environment'].lower())
    subjects.update(entry['environment'].lower() for entry in foundation.registry(operators).values())
    subjects.update(entry['publisher_environment'].lower() for entry in foundation.registry(publishers).values())
    partition = target['coordination']['table_arn'].split(':')[1]
    name = f"{target['cloud_name']}-{target['environment']}-{target['application_id']}"
    prefix = f"arn:{partition}:dynamodb:{target['region']}:{target['account_id']}:table/"
    role = f"arn:{partition}:iam::{target['account_id']}:role/job-admission/{name}-job-admission"
    key_prefix = f"arn:{partition}:kms:{target['region']}:{target['account_id']}:key/"
    rm.require(rc.text(policy['environment']) and not any(c in policy['environment'] for c in '*?')
               and policy['environment'].lower() not in subjects and policy['role_arn'] == role
               and all(rc.text(k) and k.startswith(key_prefix) and len(k) > len(key_prefix) and not any(c in k for c in '*?')
                       for k in (policy['gate_cmk_arn'], policy['ledger_cmk_arn'], coordinator['cmk_arn'])), 'CONTROLLER_AUTHORITY_CHANGED')
    return {'resolved': resolved, 'coordinator': coordinator, 'operator': policy,
            'tables': {'gate': {'table_arn': prefix + name + '-job-admission-gate', 'cmk_arn': policy['gate_cmk_arn']},
                       'ledger': {'table_arn': prefix + name + '-job-execution-ledger', 'cmk_arn': policy['ledger_cmk_arn']}}}


def request(command, evidence_id):
    rm.require(command in control.COMMANDS, 'UNSUPPORTED_COMMAND')
    rm.require((command == 'status' and evidence_id is None) or
               (command != 'status' and isinstance(evidence_id, str) and re.fullmatch(r'[A-Za-z0-9_-]+', evidence_id)), 'PROTECTED_EVIDENCE_REQUIRED')


def load_evidence(evidence_id, root=ROOT):
    return None if evidence_id is None else rm.json_bytes(artifact.exact_file(root, CONFIG + '/evidence/' + evidence_id + '.json'))


def deployment_id(command, evidence):
    if command != 'open':
        return None
    value = evidence['assessment']['deployment_operation_id']
    rm.require(rc.is_digest(value), 'INVALID_DEPLOYMENT_ID')
    return value


def session_policy(selected, command, *, mutation=False, identifier=None):
    """Session denies reduce the existing identity/boundary; they grant no new rights.

    Keep the serialized STS policy within 2,048 characters, including long ARNs.
    Ordinary mutation sessions cannot replace accounting or create gate records.
    """
    target = selected['resolved']['configuration']
    tables = selected['tables']
    statements = [{'Effect': 'Allow', 'Action': '*', 'Resource': '*'}]
    if not mutation:
        names = ['gate'] if command == 'close' else ['gate', 'ledger']
        resources = [tables[k][field] for k in names for field in ('table_arn', 'cmk_arn')]
        allowed_keys = [control.keys(target)['gate']] + ([] if command == 'close' else [control.keys(target)['accounting']])
        if command == 'open':
            resources += [target['coordination']['table_arn'], selected['coordinator']['cmk_arn'], target['coordination']['parameter_arn']]
            allowed_keys += ['ENVIRONMENT', 'OPERATION#' + identifier]
        statements += [
            {'Effect': 'Deny', 'NotAction': ['dynamodb:GetItem', 'dynamodb:DescribeTable', 'dynamodb:Scan', 'kms:Decrypt', 'kms:DescribeKey', 'ssm:GetParameter'], 'Resource': '*'},
            {'Effect': 'Deny', 'Action': '*', 'NotResource': sorted(set(resources))},
            {'Effect': 'Deny', 'Action': 'dynamodb:GetItem', 'Resource': '*', 'Condition': {'ForAnyValue:StringNotEquals': {'dynamodb:LeadingKeys': allowed_keys}}},
        ]
    else:
        rm.require(command != 'status', 'STATUS_CANNOT_MUTATE')
        if command != 'initialize-closed':
            statements.append({'Effect': 'Deny', 'Action': 'dynamodb:PutItem', 'Resource': '*'})
        else:
            statements.append({'Effect': 'Deny', 'Action': 'dynamodb:UpdateItem', 'Resource': '*'})
        if command == 'open':
            statements.append({'Effect': 'Deny', 'Action': ['dynamodb:GetItem', 'dynamodb:ConditionCheckItem'],
                               'Resource': target['coordination']['table_arn'], 'Condition': {'ForAnyValue:StringNotEquals': {'dynamodb:LeadingKeys': ['ENVIRONMENT', 'OPERATION#' + identifier]}}})
        else:
            statements.append({'Effect': 'Deny', 'Action': 'dynamodb:*', 'Resource': target['coordination']['table_arn']})
            statements.append({'Effect': 'Deny', 'Action': 'ssm:GetParameter', 'Resource': '*'})
        if command == 'close':
            statements.append({'Effect': 'Deny', 'Action': 'dynamodb:*', 'Resource': tables['ledger']['table_arn']})
    if command != 'initialize-closed':
        statements.append({'Effect': 'Deny', 'Action': 'dynamodb:Scan', 'Resource': '*'})
    result = {'Version': '2012-10-17', 'Statement': statements}
    rm.require(len(rc.canonical(result)) <= 2048, 'SESSION_POLICY_TOO_LARGE')
    return result


def table_identities(selected, dynamodb, command):
    result = {}
    for name in (['gate'] if command == 'close' else ['gate', 'ledger']):
        expected = selected['tables'][name]
        table = dynamodb.describe_table(TableName=expected['table_arn'])['Table']
        rm.require(table['TableArn'] == expected['table_arn'] and table['TableStatus'] == 'ACTIVE'
                   and rc.text(table['TableId']) and table['SSEDescription']['KMSMasterKeyArn'] == expected['cmk_arn'], 'TABLE_IDENTITY_UNAVAILABLE')
        result[name] = {'table_arn': table['TableArn'], 'table_id': table['TableId']}
        if command == 'initialize-closed':
            rm.require(not table.get('RestoreSummary'), 'RESTORED_TABLE_REQUIRES_RECOVERY')
            page = dynamodb.scan(TableName=table['TableArn'], ConsistentRead=True, Limit=1, ProjectionExpression='pk', Select='SPECIFIC_ATTRIBUTES')
            rm.require(page['Items'] == [] and not page.get('LastEvaluatedKey'), 'EXISTING_OR_INCOMPLETE_HISTORY')
    return result


def evidence_valid(selected, execution, command, tables, gate, evidence, now):
    if command == 'status':
        rm.require(evidence is None, 'STATUS_EVIDENCE_FORBIDDEN')
        return
    rm.fields(evidence, 'schema_version scope tables command expected_gate_sha256 closure_id attestor_user_id valid_until assessment references', 'INVALID_CONTROL_EVIDENCE')
    target = selected['resolved']['configuration']
    rm.require(type(evidence['schema_version']) is int and evidence['schema_version'] == 1
               and evidence['scope'] == control.scope(target) and evidence['tables'] == tables
               and evidence['command'] == command and evidence['expected_gate_sha256'] == rc.digest(gate)
               and evidence['closure_id'] == (gate['closure']['id'] if gate and gate['closure'] else None), 'EVIDENCE_BINDING_CHANGED')
    rm.require(type(evidence['attestor_user_id']) is int and evidence['attestor_user_id'] == execution['actor_id']
               and execution['actor_id'] in selected['operator']['authorized_user_ids'], 'UNAUTHORIZED_ATTESTOR')
    expires = datetime.fromisoformat(evidence['valid_until'].replace('Z', '+00:00'))
    rm.require(expires.tzinfo is not None and now < expires, 'EVIDENCE_EXPIRED')
    rm.require(isinstance(evidence['references'], list) and evidence['references'], 'SUPPORTING_REFERENCES_REQUIRED')
    for ref in evidence['references']:
        control.reference(ref)
    assessment = evidence['assessment']
    if command == 'initialize-closed':
        rm.fields(assessment, 'first_use history_intact writers_fenced provenance', 'INVALID_FIRST_USE_ASSESSMENT')
        rm.require(gate is None and all(assessment[k] is True for k in ('first_use', 'history_intact', 'writers_fenced'))
                   and rc.text(assessment['provenance']), 'FIRST_USE_NOT_ESTABLISHED')
    elif command == 'open':
        rm.fields(assessment, 'deployment_operation_id deployment_current runtime_qualified independent_fencing_established qualification_reference', 'INVALID_OPEN_ASSESSMENT')
        rm.require(all(assessment[k] is True for k in ('deployment_current', 'runtime_qualified', 'independent_fencing_established')), 'OPENING_NOT_QUALIFIED')
        deployment_id(command, evidence)
        control.reference(assessment['qualification_reference'])
    else:
        rm.fields(assessment, 'reason', 'INVALID_TRANSITION_ASSESSMENT')
        rm.require(rc.text(assessment['reason']), 'TRANSITION_REASON_REQUIRED')


def deployment_binding(selected, snapshot, evidence, token, fetch=plan.github_request):
    """Verify accepted deployment and the protected promotion at its exact source SHA.

    No plans or Terraform state are downloaded. Current AWS effects/fences remain
    the explicitly reviewed qualification assessment, not a digest claim.
    """
    target = selected['resolved']['configuration']
    promotion = artifact.validate_promotion(target)
    # Detached build evidence cannot authorize execution of a release catalog.
    rm.require(promotion['manifest']['schema_version'] == 1, 'INDEPENDENT_CATALOG_APPROVAL_REQUIRED')
    operation = snapshot['operation']
    rm.require(operation is not None, 'DEPLOYMENT_HISTORY_MISSING')
    verifier = rc.Coordinator(rc.MemoryStore(), rc.TrustedContext(rm.scope(target), target['coordination']['parameter_name'], frozenset()), lambda _: None)
    verifier._operation(operation, deployment_id('open', evidence))
    rm.require(operation['state'] == 'COMPLETED' and operation['outcome'] == 'SUCCEEDED'
               and operation['binding']['target_id'] == selected['resolved']['id'], 'DEPLOYMENT_NOT_ACCEPTED')
    artifact.verify_source_release({'source_release': operation}, token, fetch)
    executor = operation['binding']['executor']
    path = f"repos/{executor['repository']}/contents/.github/application-release/targets.json?ref={executor['workflow_sha']}"
    document = rm.json_bytes(fetch(path, token))
    rm.require(document['encoding'] == 'base64', 'DEPLOYMENT_CONFIGURATION_UNAVAILABLE')
    deployed = rm.resolve_target(base64.b64decode(document['content']), origin={'repository': executor['repository'], 'revision': executor['workflow_sha']},
                                 target_id=selected['resolved']['id'], mode='apply')['configuration']
    rm.require(deployed == target, 'DEPLOYED_TARGET_CHANGED')
    binding = operation['binding']
    rm.require(binding['source_revision'] == promotion['manifest']['source_release']['binding']['source_revision']
               and binding['foundation'] == promotion['manifest']['source_release']['binding']['foundation'], 'DEPLOYED_PACKAGE_BINDING_CHANGED')
    return {'foundation': binding['foundation'], 'deployment_operation_id': operation['operation_id'],
            'deployment_binding_sha256': operation['binding_sha256'], 'deployment_workflow_sha': executor['workflow_sha'],
            'source_revision': binding['source_revision'], 'application_target_sha256': rc.digest(target),
            'promotion_sha256': rc.digest(promotion), 'package': promotion['receipt']['package'],
            'admission_generation': promotion['manifest']['admission_generation'], 'catalog_sha256': promotion['manifest']['catalog_sha256'],
            'qualification_reference': evidence['assessment']['qualification_reference']}


def candidate(selected, execution, command, evidence_id, tables, snapshot, evidence, now, token, fetch=plan.github_request):
    request(command, evidence_id)
    target, gate = selected['resolved']['configuration'], snapshot['gate']
    if gate is not None:
        control.validate_gate(gate, target, tables, closing=command == 'close')
    if command != 'close':
        if gate is None:
            rm.require(snapshot.get('accounting') is None, 'ORPHAN_ACCOUNTING_HISTORY')
        else:
            control.validate_accounting(snapshot.get('accounting'), gate, target)
    evidence_valid(selected, execution, command, tables, gate, evidence, now)
    opening = deployment_binding(selected, snapshot, evidence, token, fetch) if command == 'open' else None
    return {'schema_version': 1, 'execution_allowed': False, 'target_id': selected['resolved']['id'],
            'selection_sha256': rc.digest(selected), 'command': command, 'tables': tables,
            'gate': gate, 'expected_gate_sha256': rc.digest(gate), 'accounting_observation': snapshot.get('accounting'),
            'approval_binding': opening, 'evidence_id': evidence_id, 'evidence': evidence,
            'execution': {k: execution[k] for k in ('repository', 'workflow_ref', 'workflow_sha', 'commit_sha', 'run_id', 'run_attempt', 'actor_id')}}


def retain(selected, execution, name, value, s3):
    target = selected['resolved']['configuration']
    key = f"job-admission-evidence/{target['application_id']}/{execution['run_id']}/1/{name}.json"
    version = artifact.put_version(s3, target['artifacts'], key, rc.canonical(value), 'application/json')
    from urllib.parse import quote
    return {'uri': f"s3://{version['bucket']}/{version['key']}?versionId={quote(version['version_id'], safe='')}", 'sha256': version['sha256']}


def mutate(selected, execution, command, evidence_id, packet, evidence, dynamodb, s3, read_publication, token,
           fetch=plan.github_request, clock=lambda: datetime.now(timezone.utc), store_factory=control.DynamoStore):
    apply.require_stage(execution, 'mutate')
    request(command, evidence_id)
    rm.require(command != 'status', 'STATUS_CANNOT_MUTATE')
    tables = table_identities(selected, dynamodb, command)
    target = selected['resolved']['configuration']
    store = store_factory(dynamodb, target, tables)
    observed = store.read(command, deployment_id(command, evidence))
    # Preserve the informational inspection counters, while verifying current
    # metadata/counter invariants separately in Controller's live transaction.
    expected_snapshot = dict(observed, gate=packet['gate'], accounting=packet['accounting_observation'])
    expected = candidate(selected, execution, command, evidence_id, tables, expected_snapshot, evidence, clock(), token, fetch)
    rm.require(rc.canonical(expected) == rc.canonical(packet) and rc.digest(observed['gate']) == packet['expected_gate_sha256'], 'STALE_OR_SUBSTITUTED_PACKET')
    review = operator.approval(selected, execution, packet, token, fetch, job_names=JOB_NAMES)
    retained = retain(selected, execution, 'decision', {'candidate': packet, 'approval': review}, s3)
    # Recheck table incarnation, first-use scan, and evidence expiry after retention.
    rm.require(table_identities(selected, dynamodb, command) == tables, 'TABLE_INCARNATION_CHANGED')
    evidence_valid(selected, execution, command, tables, packet['gate'], evidence, clock())
    context = control.TrustedContext(target, tables, frozenset({command}), packet['expected_gate_sha256'], rc.digest(packet), retained,
                                     first_use_verified=command == 'initialize-closed', approval_binding=packet['approval_binding'])
    result = control.Controller(store, context, read_publication).execute(command)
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
    args = parser.parse_args()
    env = os.environ
    try:
        execution = plan.identity(env)
        execution['actor_id'] = int(env['GITHUB_ACTOR_ID'])
        rm.require(plan.git_head(ROOT) == execution['commit_sha'] and plan.git_clean(ROOT), 'PLATFORM_CHECKOUT_CHANGED')
        raw = lambda relative: artifact.exact_file(ROOT, relative)
        selected = select_target(raw(CONFIG + '/targets.json'), raw('.github/application-release/targets.json'), raw('.github/application-release/coordinators.json'),
                                 raw('.github/foundation-release/targets.json'), raw('.github/release-operator/targets.json'), raw('.github/broker-artifacts/targets.json'), env['RELEASE_TARGET'], execution)
        command, evidence_id = env['ADMISSION_COMMAND'], env.get('ADMISSION_EVIDENCE_ID') or None
        request(command, evidence_id)
        evidence = load_evidence(evidence_id)
        identifier = deployment_id(command, evidence)
        if args.stage == 'select':
            plan.emit('selected', selected, env)
            plan.emit('read_policy', session_policy(selected, command, identifier=identifier), env)
            if command != 'status':
                plan.emit('mutation_policy', session_policy(selected, command, mutation=True, identifier=identifier), env)
            return 0
        apply.require_stage(execution, args.stage)
        token = env['RELEASE_GITHUB_TOKEN']
        target = selected['resolved']['configuration']
        role = target['coordination']['coordinator_role_arn'] if args.stage == 'inspect' else selected['operator']['role_arn']
        client = plan.aws_session(env, target['region'], role)
        dynamodb = client('dynamodb')
        if args.stage == 'inspect':
            apply.github_state(execution, token)
            operator.github_actor(execution, token)
            rm.require(execution['actor_id'] in selected['operator']['authorized_user_ids'], 'UNAUTHORIZED_REQUESTER')
            tables = table_identities(selected, dynamodb, command)
            store = control.DynamoStore(dynamodb, target, tables)
            if command == 'status':
                result = control.Controller(store, control.TrustedContext(target, tables, frozenset({'status'})), lambda _: None).execute('status')
            else:
                observed = store.read(command, identifier)
                result = candidate(selected, execution, command, evidence_id, tables, observed, evidence, datetime.now(timezone.utc), token)
                plan.emit('candidate', result, env)
        else:
            result = mutate(selected, execution, command, evidence_id, rc.read_json(env['ADMISSION_CANDIDATE']), evidence, dynamodb, client('s3'), rc.SsmPublicationReader(client('ssm')), token)
            plan.emit('result', result, env)
        with Path(env['GITHUB_STEP_SUMMARY']).open('a') as summary:
            summary.write('Job-admission control evidence; no execution grant or automatic retry.\n\n```json\n' + rc.canonical(result).decode() + '\n```\n')
        if args.stage == 'mutate':
            return 0 if result['receipt_retained'] and result['result']['status'] in {'COMMITTED', 'OBSERVED'} else 1
        return 0 if command != 'status' or result['status'] == 'OBSERVED' else 1
    except Exception:
        print('Job-admission control rejected or uncertain; inspect retained evidence and records. No automatic retry or activation.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())

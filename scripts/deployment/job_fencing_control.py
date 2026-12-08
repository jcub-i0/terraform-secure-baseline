#!/usr/bin/env python3
"""Protected fencing workflow adapter. AWS jobs ship disabled."""
import argparse
from copy import deepcopy
from datetime import datetime, timezone
import os
from pathlib import Path
import re

import application_release_apply as apply
import application_release_plan as plan
import broker_artifact as artifact
import foundation_release as foundation
import job_admission as gates
import job_fencing as core
import release_coordinator as rc
import release_manifest as rm
import release_operator as operator

ROOT = Path(__file__).resolve().parents[2]
CONFIG = '.github/job-fencing'
JOB_NAMES = {'inspect': 'Inspect writer fencing decision', 'mutate': 'Approve writer fencing operation'}


def select_target(raw, foundations, applications, registries, identifier, execution):
    registrations = foundation.registry(raw)
    policy = deepcopy(registrations[identifier])
    all_subjects = [value.lower().replace(':', '%3a') for entry in registrations.values() for value in entry['environments'].values()]
    rm.require(len(all_subjects) == len(set(all_subjects)), 'SHARED_FENCING_AUTHORITY')
    policy.setdefault('require_independent_operator_approval', True)
    rm.fields(policy, 'foundation_target environments roles authorized_user_ids require_independent_operator_approval qualification inventory', 'INVALID_FENCING_POLICY')
    target = foundation.registry(foundations)[policy['foundation_target']]
    foundation.validate_target(target)
    rm.require(execution['run_attempt'] == 1 and execution['repository'] == target['execution']['repository']
               and execution['ref'] == target['source']['allowed_refs'][0]
               and execution['workflow_ref'] == f"{execution['repository']}/.github/workflows/job-fencing.yml@{execution['ref']}"
               and execution['workflow_sha'] == execution['commit_sha'], 'FENCING_WORKFLOW_CHANGED')
    selected = {'resolved': {'id': identifier, 'configuration': target}, 'operator': policy}
    foundation.verify_application_registration(selected, applications)
    selected['applications'] = {key: value for key, value in foundation.registry(applications).items()
                                if value['coordination']['table_arn'] == target['coordination']['table_arn']}
    rm.require(selected['applications'], 'REGISTERED_APPLICATIONS_REQUIRED')
    for app in selected['applications'].values():
        rm._target(app)
        rm.require(all(app[k] == target[k] for k in ('environment', 'account_id', 'region'))
                   and all(app['artifacts'][k] == target['artifacts'][k] for k in ('bucket', 'kms_key_id')), 'FOREIGN_APPLICATION_SCOPE')
    rm.fields(policy['roles'], 'inspect fence publish', 'INVALID_FENCING_ROLES')
    rm.fields(policy['environments'], 'inspect fence publish', 'INVALID_FENCING_ENVIRONMENTS')
    partition = target['coordination']['table_arn'].split(':')[1]
    prefix = f"arn:{partition}:iam::{target['account_id']}:role/job-fencing/{target['cloud_name']}-{target['environment']}-job-fencing-"
    rm.require(all(value == prefix + key for key, value in policy['roles'].items()), 'FENCING_ROLE_CHANGED')
    environments = [v.lower().replace(':', '%3a') for v in policy['environments'].values()]
    rm.require(len(set(environments)) == 3 and all(rc.text(v) and not any(c in v for c in '*?$') for v in environments), 'SHARED_FENCING_AUTHORITY')
    existing = set()
    # OIDC environment subjects do not identify a workflow. Reject overlap with
    # every existing protected operational environment in the platform registry.
    def collect(value):
        if isinstance(value, dict):
            for key, item in value.items():
                if isinstance(item, str) and (key == 'environment' or key.endswith('_environment')):
                    existing.add(item.lower().replace(':', '%3a'))
                else:
                    collect(item)
        elif isinstance(value, list):
            for item in value:
                collect(item)
    for registry in [foundations, applications, *registries]:
        collect(rm.json_bytes(registry))
    rm.require(not set(environments).intersection(existing), 'SHARED_FENCING_AUTHORITY')
    rm.require(type(policy['require_independent_operator_approval']) is bool and policy['authorized_user_ids']
               and all(rc.integer(v, 1) for v in policy['authorized_user_ids']), 'INVALID_APPROVAL_POLICY')
    gates.reference(policy['qualification'])
    core.inventory(selected)
    return selected


def request(command, evidence_id):
    rm.require(command in core.COMMANDS, 'UNSUPPORTED_COMMAND')
    rm.require((command == 'inspect' and evidence_id is None) or
               (command != 'inspect' and isinstance(evidence_id, str) and re.fullmatch(r'[A-Za-z0-9_-]+', evidence_id)), 'PROTECTED_EVIDENCE_REQUIRED')


def session_policy(command, mutation=False):
    actions = ['iam:GetRole', 'iam:ListAttachedRolePolicies', 'dynamodb:DescribeTable', 'dynamodb:GetItem',
               's3:GetObjectVersion', 'kms:Decrypt', 'kms:DescribeKey', 'ecs:DescribeTasks']
    if mutation:
        rm.require(command in {'fence', 'publish-source'}, 'INSPECTION_CANNOT_MUTATE')
        actions += ['s3:PutObject', 'kms:GenerateDataKey', 'kms:Encrypt']
        if command == 'fence':
            actions += ['iam:AttachRolePolicy']
    return {'Version': '2012-10-17', 'Statement': [{'Effect': 'Allow', 'Action': actions, 'Resource': '*'}]}


def inspect(selected, execution, command, evidence, iam, dynamodb, s3, ecs, now):
    roles, controls = core.inspect_roles(selected, iam), core.control_snapshot(selected, dynamodb)
    if command == 'inspect':
        return {'schema_version': 1, 'execution_allowed': False, 'effective_quiescence_established': False,
                'inventory_sha256': rc.digest(core.inventory(selected)), 'control_sha256': rc.digest(controls),
                'roles': roles, 'tables': [{k: v[k] for k in ('table_arn', 'table_id', 'pk')} for v in controls]}
    packet = core.candidate(selected, execution, command, evidence, roles, controls, now)
    if command == 'publish-source':
        rm.require(all(v['attached'] for v in roles), 'FENCE_NOT_INSTALLED')
        source, request_digest = core.prepare_source(selected, evidence, dynamodb, s3, ecs)
        packet.update(source_sha256=core.source_approval_digest(source), request_sha256=request_digest)
    return packet


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('stage', choices=('select', 'inspect', 'mutate'))
    args, env = parser.parse_args(), os.environ
    try:
        execution = plan.identity(env)
        execution['actor_id'] = int(env['GITHUB_ACTOR_ID'])
        rm.require(plan.git_head(ROOT) == execution['commit_sha'] and plan.git_clean(ROOT), 'PLATFORM_CHECKOUT_CHANGED')
        raw = lambda name: artifact.exact_file(ROOT, name)
        selected = select_target(raw(CONFIG + '/targets.json'), raw('.github/foundation-release/targets.json'), raw('.github/application-release/targets.json'),
                                 [raw(p) for p in ('.github/application-release/coordinators.json', '.github/release-operator/targets.json',
                                                   '.github/broker-artifacts/targets.json', '.github/job-admission/targets.json', '.github/job-recovery/targets.json')],
                                 env['RELEASE_TARGET'], execution)
        command, evidence_id = env['FENCING_COMMAND'], env.get('FENCING_EVIDENCE_ID') or None
        request(command, evidence_id)
        mode = 'publish' if command == 'publish-source' else 'fence'
        policy = selected['operator']
        if args.stage == 'select':
            plan.emit('selected', selected, env)
            plan.emit('mutation_environment', policy['environments'][mode], env)
            plan.emit('mutation_role', policy['roles'][mode], env)
            plan.emit('read_policy', session_policy(command), env)
            if command != 'inspect':
                plan.emit('mutation_policy', session_policy(command, True), env)
            return 0
        apply.require_stage(execution, args.stage)
        token = env['RELEASE_GITHUB_TOKEN']
        client = plan.aws_session(env, selected['resolved']['configuration']['region'], policy['roles']['inspect' if args.stage == 'inspect' else mode])
        iam, dynamodb, s3, ecs = [client(name) for name in ('iam', 'dynamodb', 's3', 'ecs')]
        evidence = rm.json_bytes(raw(CONFIG + '/evidence/' + evidence_id + '.json')) if evidence_id else None
        if args.stage == 'inspect':
            apply.github_state(execution, token)
            operator.github_actor(execution, token)
            rm.require(execution['actor_id'] in policy['authorized_user_ids'], 'UNAUTHORIZED_REQUESTER')
            result = inspect(selected, execution, command, evidence, iam, dynamodb, s3, ecs, datetime.now(timezone.utc))
            plan.emit('candidate', result, env)
        else:
            rm.require(command != 'inspect', 'INSPECTION_CANNOT_MUTATE')
            packet = rc.read_json(env['FENCING_CANDIDATE'])
            approval_scope = deepcopy(selected)
            approval_scope['operator']['environment'] = policy['environments'][mode]
            review = operator.approval(approval_scope, execution, packet, token, job_names=JOB_NAMES)
            if command == 'fence':
                result = core.install(selected, execution, packet, evidence, iam, dynamodb, s3, review)
            else:
                result = core.publish(selected, execution, packet, evidence, iam, dynamodb, s3, ecs, review)
            plan.emit('result', result, env)
        with Path(env['GITHUB_STEP_SUMMARY']).open('a') as summary:
            summary.write('Writer fencing/evidence; no quiescence or deployment grant.\n\n```json\n' + rc.canonical(result).decode() + '\n```\n')
        return 0 if args.stage != 'mutate' or result['receipt_retained'] and result['status'] in {'INSTALLATION_COMPLETE', 'SOURCE_PUBLISHED'} else 1
    except Exception:
        import sys
        print('Fencing/evidence rejected or uncertain. Inspect retained records; use a fresh dispatch. No automatic unfencing.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())

"""Protected launcher selection and offline Terraform plan/state verification."""

from copy import deepcopy
import re

import release_manifest as rm


SELECTION = 'approved_launcher_task_definition_arns'


def _revision_of(arn, family):
    return isinstance(arn, str) and re.fullmatch(re.escape(family) + r':[1-9][0-9]*', arn) is not None


def validate_selection(target, inventory):
    """Only protected application targets with a detached package supply this map."""
    selection = target.get(SELECTION)
    rm.require(isinstance(selection, dict) and selection and selection.keys() == inventory.keys(),
               'LAUNCHER_SELECTION_REQUIRED')
    partition = target['coordination']['table_arn'].split(':')[1]
    prefix = (f"arn:{partition}:ecs:{target['region']}:{target['account_id']}:task-definition/"
              f"{target['cloud_name']}-{target['environment']}-{target['application_id']}-job-")
    for key, arn in selection.items():
        family = prefix + key
        rm.require(_revision_of(arn, family) and _revision_of(inventory[key]['task_definition_arn'], family),
                   'LAUNCHER_FAMILY_CHANGED')


def protected_inputs(target, jobs):
    """Use the same validated pins for application releases and retirement preparation."""
    if target['broker_artifact']['manifest']['schema_version'] == 1:
        return {}
    selected = target[SELECTION]
    rm.require(isinstance(jobs, dict) and jobs.keys() == selected.keys(), 'LAUNCHER_JOB_COVERAGE_CHANGED')
    return {SELECTION: deepcopy(selected)}


def _check_policy(policy, binding, revision, cluster):
    # Compare the two grants emitted by ecs_job_broker. Neither statement order
    # nor descriptive Sids determine authorization.
    rm.require(isinstance(policy.get('policy'), str), 'LAUNCHER_POLICY_UNKNOWN')
    document = rm.json_bytes(policy['policy'].encode())
    rm.require(isinstance(document, dict) and document.get('Version') == '2012-10-17'
               and isinstance(document.get('Statement'), list), 'LAUNCHER_POLICY_CHANGED')
    expected = {
        'ecs:RunTask': ([revision], {'ArnEquals': {'ecs:cluster': cluster}}),
        'iam:PassRole': ([binding['execution_role_arn'], binding['task_role_arn']],
                         {'StringEquals': {'iam:PassedToService': 'ecs-tasks.amazonaws.com'}}),
    }
    for statement in document['Statement']:
        rm.require(isinstance(statement, dict) and statement.get('Effect') == 'Allow'
                   and set(statement) <= {'Sid', 'Effect', 'Action', 'Resource', 'Condition'},
                   'LAUNCHER_POLICY_CHANGED')
        action = statement.get('Action')
        if isinstance(action, list) and len(action) == 1:
            action = action[0]
        rm.require(isinstance(action, str) and action in expected, 'LAUNCHER_POLICY_CHANGED')
        arns, condition = expected.pop(action)
        actual = statement.get('Resource')
        actual = actual if isinstance(actual, list) else [actual]
        rm.require(all(isinstance(arn, str) for arn in actual) and sorted(actual) == sorted(arns)
                   and statement.get('Condition') == condition, 'LAUNCHER_POLICY_CHANGED')
    rm.require(not expected, 'LAUNCHER_POLICY_CHANGED')


def verify(values, prepared, *, output_changes=None, applied=False):
    """Verify approved grants separately from the revision being registered."""
    from application_release_apply import state_resources

    target = prepared['resolved']['configuration']
    manifest = target['broker_artifact']['manifest']
    selected = target[SELECTION]
    inventory = manifest['inventory']['jobs']
    outputs = values['outputs']
    cluster = outputs['foundation']['value']['ecs']['cluster_arn']
    rm.require(cluster == manifest['build_catalog']['cluster_arn'], 'PLANNED_FOUNDATION_NETWORK_CHANGED')
    rm.require(prepared['inputs'].get(SELECTION) == selected
               and outputs.get('launcher_task_definition_arns', {}).get('value') == selected,
               'LAUNCHER_SELECTION_CHANGED')
    change = (output_changes or {}).get('jobs', {})
    jobs = outputs.get('jobs', {}).get('value')
    if jobs is None and not applied:
        # Terraform can omit the entire composite output when only the new
        # revision is unknown. Its after image retains the known identities.
        jobs = change.get('after')
    rm.require(isinstance(jobs, dict) and jobs.keys() == selected.keys() == inventory.keys(),
               'PLANNED_JOB_IDENTITIES_CHANGED')
    # Bind grants to the actual IAM role. The Terraform label and policy Sids
    # are not authorization boundaries. Reject duplicate inline policies.
    by_role = {job['launcher_role_arn'].rsplit('/', 1)[-1]: key for key, job in inventory.items()}
    policies = {}
    for resource in state_resources(values['root_module']):
        if resource['type'] != 'aws_iam_role_policy':
            continue
        policy = resource['values']
        key = by_role.get(policy.get('role'))
        if key is not None:
            rm.require(key not in policies, 'LAUNCHER_POLICY_COVERAGE_CHANGED')
            policies[key] = policy
    rm.require(policies.keys() == selected.keys(), 'LAUNCHER_POLICY_COVERAGE_CHANGED')
    for key, revision in selected.items():
        binding, job = inventory[key], jobs[key]
        task = job.get('task_definition') if isinstance(job, dict) else None
        family = revision.rsplit(':', 1)[0]
        rm.require(isinstance(task, dict) and task.get('family') == family.rsplit('/', 1)[-1]
                   and all(isinstance(job.get(role), dict) and job[role].get('arn') == binding[role + '_arn']
                           for role in ('launcher_role', 'execution_role', 'task_role'))
                   and all(task.get(role) == binding[role] for role in ('execution_role_arn', 'task_role_arn')),
                   'PLANNED_JOB_IDENTITIES_CHANGED')
        registered = task.get('arn')
        if registered is None:
            unknown = change.get('after_unknown', {})
            rm.require(not applied and isinstance(unknown, dict)
                       and unknown.get(key, {}).get('task_definition', {}).get('arn') is True,
                       'REGISTERED_JOB_REVISION_UNKNOWN')
        else:
            rm.require(_revision_of(registered, family), 'REGISTERED_JOB_REVISION_CHANGED')
        _check_policy(policies[key], binding, revision, cluster)

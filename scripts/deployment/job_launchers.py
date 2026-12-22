"""Protected launcher selection, reviewed Terraform updates and read-only IAM verification."""

from copy import deepcopy
from dataclasses import dataclass
import re

import release_manifest as rm


SELECTION = 'approved_launcher_task_definition_arns'
OUTPUT = 'launcher_task_definition_arns'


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


def _document(policy):
    rm.require(isinstance(policy, dict) and isinstance(policy.get('policy'), str), 'LAUNCHER_POLICY_UNKNOWN')
    return rm.json_bytes(policy['policy'].encode())


def _policy_revision(document, binding, cluster):
    # Compare the two grants emitted by ecs_job_broker. Neither statement order
    # nor descriptive Sids determine authorization.
    rm.require(isinstance(document, dict) and document.get('Version') == '2012-10-17'
               and isinstance(document.get('Statement'), list), 'LAUNCHER_POLICY_CHANGED')
    expected = {
        'ecs:RunTask': (None, {'ArnEquals': {'ecs:cluster': cluster}}),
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
        rm.require(statement.get('Condition') == condition, 'LAUNCHER_POLICY_CHANGED')
        if action == 'ecs:RunTask':
            family = binding['task_definition_arn'].rsplit(':', 1)[0]
            rm.require(len(actual) == 1 and _revision_of(actual[0], family), 'LAUNCHER_POLICY_CHANGED')
            revision = actual[0]
        else:
            rm.require(all(isinstance(arn, str) for arn in actual) and sorted(actual) == sorted(arns),
                       'LAUNCHER_POLICY_CHANGED')
    rm.require(not expected, 'LAUNCHER_POLICY_CHANGED')
    return revision


def _role_name(value):
    rm.require(isinstance(value, str) and value and value == value.strip(), 'LAUNCHER_POLICY_TARGET_UNKNOWN')
    return value.casefold()


def _check_mirror(role, grant, changes, binding, cluster):
    # aws_iam_role also reports inline policies managed by aws_iam_role_policy.
    # A second name or document must never be treated as another harmless copy.
    entries = role['values']['inline_policy']
    current = grant['values']
    rm.require(isinstance(entries, list) and len(entries) == 1 and isinstance(entries[0], dict)
               and rm.text(current.get('name')) and entries[0].get('name') == current['name'],
               'LAUNCHER_POLICY_COVERAGE_CHANGED')
    document = _document(entries[0])
    if _policy_revision(document, binding, cluster) == _policy_revision(_document(current), binding, cluster):
        return

    # During a promotion the unchanged role can still show the pre-update
    # document, even in the state immediately after Apply. Require the saved
    # plan to prove an in-place update of that very same named policy.
    role_change = changes.get(role.get('address'), {})
    update = changes.get(grant.get('address'), {})
    before = update.get('before') or {}
    after = update.get('after') or {}
    rm.require(role_change.get('actions') == ['no-op']
               and all((role_change.get(side) or {}).get('inline_policy') == entries for side in ('before', 'after'))
               and update.get('actions') == ['update']
               and before.get('name') == after.get('name') == current['name']
               and _role_name(before.get('role')) == _role_name(after.get('role')) == _role_name(current['role'])
               and _document(before) == document and _document(after) == _document(current),
               'LAUNCHER_POLICY_CHANGED')


def _has_unknowns(mask):
    # Terraform retains containers such as [{}] for fully known nested blocks.
    if isinstance(mask, dict):
        return any(_has_unknowns(value) for value in mask.values())
    if isinstance(mask, list):
        return any(_has_unknowns(value) for value in mask)
    return mask is not False


def _launcher_policies(resources, inventory, resource_changes, cluster):
    by_role = {_role_name(job['launcher_role_arn'].rsplit('/', 1)[-1]): key for key, job in inventory.items()}
    rm.require(len(by_role) == len(inventory), 'LAUNCHER_POLICY_COVERAGE_CHANGED')
    changes = {}
    for row in resource_changes:
        if row.get('mode', 'managed') == 'managed' and row['type'] in ('aws_iam_role', 'aws_iam_role_policy'):
            rm.require(row['address'] not in changes, 'LAUNCHER_POLICY_COVERAGE_CHANGED')
            changes[row['address']] = row['change']
    policies, mirrors = {}, {}
    for resource in resources:
        if resource.get('mode', 'managed') != 'managed' or resource['type'] not in ('aws_iam_role', 'aws_iam_role_policy'):
            continue
        values = resource['values']
        if resource['type'] == 'aws_iam_role_policy':
            # An unresolved target could add a second grant to any launcher.
            key = by_role.get(_role_name(values.get('role')))
            if key is not None:
                rm.require(key not in policies, 'LAUNCHER_POLICY_COVERAGE_CHANGED')
                policies[key] = resource
        elif resource['type'] == 'aws_iam_role':
            unknown = changes.get(resource.get('address'), {}).get('after_unknown', {})
            pending = _has_unknowns(unknown.get('inline_policy', False))
            if not pending and values.get('inline_policy') in (None, []):
                continue
            key = by_role.get(_role_name(values.get('name')))
            if key is not None:
                rm.require(not pending and key not in mirrors, 'LAUNCHER_POLICY_UNKNOWN')
                mirrors[key] = resource
    rm.require(policies.keys() == inventory.keys(), 'LAUNCHER_POLICY_COVERAGE_CHANGED')
    for row in resource_changes:
        if row['type'] != 'aws_iam_role_policy' or row.get('mode', 'managed') != 'managed':
            continue
        # A deleted or retargeted grant can be absent from planned_values.
        # Never let an alternate address write to the same launcher.
        for side in ('before', 'after'):
            image = row['change'].get(side)
            if image and image.get('role') is not None:
                key = by_role.get(_role_name(image['role']))
                rm.require(key is None or policies[key].get('address') == row['address'],
                           'LAUNCHER_POLICY_COVERAGE_CHANGED')
    for key, role in mirrors.items():
        _check_mirror(role, policies[key], changes, inventory[key], cluster)
        # A converged copy must not erase evidence of a different pre-write
        # grant. Check the role in the reviewed plan as well as the observation.
        saved = changes.get(role.get('address'), {})
        if saved.get('actions') == ['no-op'] and (saved.get('before') or {}).get('inline_policy'):
            _check_mirror(dict(role, values=saved['before']), policies[key], changes, inventory[key], cluster)
    return policies, mirrors, changes


def _check_trust(document, broker_arn):
    rm.require(isinstance(document, dict) and set(document) == {'Version', 'Statement'}
               and document['Version'] == '2012-10-17' and isinstance(document['Statement'], list)
               and len(document['Statement']) == 1, 'LAUNCHER_TRUST_CHANGED')
    statement = document['Statement'][0]
    rm.require(isinstance(statement, dict) and set(statement) <= {'Sid', 'Effect', 'Action', 'Principal'}
               and statement.get('Effect') == 'Allow' and statement.get('Action') in ('sts:AssumeRole', ['sts:AssumeRole'])
               and statement.get('Principal') in ({'AWS': broker_arn}, {'AWS': [broker_arn]}), 'LAUNCHER_TRUST_CHANGED')


@dataclass(frozen=True)
class LauncherPromotion:
    """One reviewed effect. This carries neither credentials nor an execution grant."""

    address: str
    role_arn: str
    role_id: str
    boundary: str
    broker_arn: str
    policy_name: str
    before: str
    after: str

    @property
    def role_name(self):
        return self.role_arn.rsplit('/', 1)[-1]

    def verify_request(self, action, arguments):
        """Compare the complete proposed IAM call with the saved policy update."""
        rm.require(action == 'PutRolePolicy' and isinstance(arguments, dict)
                   and set(arguments) == {'RoleName', 'PolicyName', 'PolicyDocument'}
                   and arguments['RoleName'] == self.role_name and arguments['PolicyName'] == self.policy_name
                   and isinstance(arguments['PolicyDocument'], str)
                   and rm.json_bytes(arguments['PolicyDocument'].encode()) == rm.json_bytes(self.after.encode()),
                   'LAUNCHER_REQUEST_CHANGED')

    def verify_iam(self, reader, *, after):
        """Use a separately authorized read-only client. Never infer a live read from state."""
        rm.require(type(after) is bool, 'LAUNCHER_OBSERVATION_REQUIRED')
        role = reader.get_role(RoleName=self.role_name).get('Role')
        rm.require(isinstance(role, dict) and role.get('Arn') == self.role_arn and role.get('RoleName') == self.role_name
                   and role.get('RoleId') == self.role_id and role.get('PermissionsBoundary') == {
                       'PermissionsBoundaryType': 'Policy', 'PermissionsBoundaryArn': self.boundary},
                   'LAUNCHER_ROLE_CHANGED')
        _check_trust(role.get('AssumeRolePolicyDocument'), self.broker_arn)
        inline = reader.list_role_policies(RoleName=self.role_name)
        attached = reader.list_attached_role_policies(RoleName=self.role_name)
        # Complete inventory is exactly one inline policy and zero attachments.
        rm.require(inline.get('IsTruncated') is False and inline.get('PolicyNames') == [self.policy_name]
                   and attached.get('IsTruncated') is False and attached.get('AttachedPolicies') == [],
                   'LAUNCHER_POLICY_COVERAGE_CHANGED')
        policy = reader.get_role_policy(RoleName=self.role_name, PolicyName=self.policy_name)
        expected = self.after if after else self.before
        rm.require(policy.get('RoleName') == self.role_name and policy.get('PolicyName') == self.policy_name
                   and policy.get('PolicyDocument') == rm.json_bytes(expected.encode()), 'LAUNCHER_POLICY_CHANGED')


def _check_promotion_scope(address, resource_changes, output_changes, drift):
    for row in resource_changes:
        if row.get('mode') == 'data':
            rm.require(row['change'].get('actions') in (['read'], ['no-op']), 'LAUNCHER_PLAN_CHANGED')
            continue
        expected = ['update'] if row['address'] == address else ['no-op']
        rm.require(row.get('mode', 'managed') == 'managed' and row['change'].get('actions') == expected
                   and not row.get('previous_address') and not row.get('deposed')
                   and row['change'].get('importing') is None, 'LAUNCHER_PLAN_CHANGED')
    rm.require(all(change.get('actions') == ['no-op'] for name, change in (output_changes or {}).items()
                   if name != OUTPUT), 'LAUNCHER_PLAN_CHANGED')
    rm.require(not any(row.get('mode', 'managed') == 'managed' for row in drift), 'LAUNCHER_PLAN_DRIFT')


def _prior_launcher_grant(grant, resource_changes, drift):
    # Refresh can remove the policy from the plan's before image. Check both
    # its Terraform address and the IAM role, even across an address change.
    if any(row.get('mode', 'managed') == 'managed' and row['address'] == grant['address'] for row in drift):
        return True
    role = _role_name(grant['values']['role'])
    for row in (*resource_changes, *drift):
        if row.get('mode', 'managed') != 'managed':
            continue
        before = row['change'].get('before') or {}
        if row.get('type') == 'aws_iam_role_policy' and before.get('role') and _role_name(before['role']) == role:
            return True
        if row.get('type') == 'aws_iam_role' and before.get('inline_policy') and _role_name(before['name']) == role:
            return True
    return False


def _promotion(target, policies, mirrors, changes, cluster, resource_changes, output_changes, drift, applied):
    selected = target[SELECTION]
    selection = (output_changes or {}).get(OUTPUT, {})
    previous = selection.get('before')
    updates = set()
    for key, grant in policies.items():
        change = changes.get(grant.get('address'), {})
        if change.get('actions') == ['create']:
            # Refresh also reports a deleted grant as a new create. Only an
            # initial selection with no prior grant may use ordinary Apply.
            rm.require(selection.get('actions') == ['create'] and previous is None
                       and selection.get('after') == selected and not _has_unknowns(selection.get('after_unknown', {}))
                       and change.get('before') is None and not _prior_launcher_grant(grant, resource_changes, drift),
                       'LAUNCHER_POLICY_RECOVERY_REQUIRED')
        elif change.get('actions') not in (None, ['no-op']):
            updates.add(key)
    if not updates and previous in (None, selected) and selection.get('actions') != ['update']:
        return None
    rm.require(len(updates) == 1, 'LAUNCHER_UPDATE_REQUIRED')
    key, = updates
    grant = policies[key]
    role = mirrors.get(key)
    rm.require(role is not None, 'LAUNCHER_ROLE_REQUIRED')
    binding = target['broker_artifact']['manifest']['inventory']['jobs'][key]
    update = changes[grant['address']]
    parent = changes.get(role.get('address'), {})
    rm.require(update.get('actions') == ['update'] and parent.get('actions') == ['no-op']
               and not _has_unknowns(update.get('after_unknown', {}))
               and not _has_unknowns(parent.get('after_unknown', {})), 'LAUNCHER_UPDATE_REQUIRED')
    _check_promotion_scope(grant['address'], resource_changes, output_changes, drift)

    before, after = update.get('before'), update.get('after')
    old_policy, new_policy = _document(before), _document(after)
    old = _policy_revision(old_policy, binding, cluster)
    new = _policy_revision(new_policy, binding, cluster)
    rm.require(set(old_policy) == set(new_policy) == {'Version', 'Statement'}
               and old != new and new == selected[key] and before == dict(after, policy=before['policy']),
               'LAUNCHER_POLICY_CHANGED')
    if not applied or output_changes is not None:
        rm.require(selection.get('actions') == ['update'] and not _has_unknowns(selection.get('after_unknown', {}))
                   and previous == {**selected, key: old} and selection.get('after') == selected,
                   'LAUNCHER_SELECTION_CHANGED')

    arn = binding['launcher_role_arn']
    name = arn.rsplit('/', 1)[-1]
    boundary = target.get('runtime_permissions_boundary_arns', {}).get(name)
    prefix = f"{target['cloud_name']}-{target['environment']}-{target['application_id']}"
    broker = arn.split(':role/')[0] + ':role/' + prefix + '-job-broker-execution'
    saved = parent.get('before')
    rm.require(isinstance(saved, dict) and saved == parent.get('after') and rm.text(saved.get('unique_id'))
               and rm.text(boundary) and saved.get('permissions_boundary') == boundary
               and saved.get('name') == name and saved.get('arn') == arn and saved.get('managed_policy_arns') == []
               and isinstance(saved.get('assume_role_policy'), str), 'LAUNCHER_ROLE_CHANGED')
    _check_trust(rm.json_bytes(saved['assume_role_policy'].encode()), broker)
    for field in ('name', 'arn', 'unique_id', 'permissions_boundary', 'assume_role_policy', 'managed_policy_arns'):
        rm.require(role['values'].get(field) == saved[field], 'LAUNCHER_ROLE_CHANGED')
    entries = saved.get('inline_policy')
    rm.require(isinstance(entries, list) and len(entries) == 1 and isinstance(entries[0], dict)
               and (applied or role['values'].get('inline_policy') == entries)
               and entries[0].get('name') == before.get('name') == grant['values'].get('name')
               and before.get('role') == grant['values'].get('role') == name
               and _document(entries[0]) == old_policy and new_policy == _document(grant['values']),
               'LAUNCHER_POLICY_CHANGED')
    # Applied state can corroborate a reviewed update but cannot issue another
    # request. Only the plan path above verifies the prior selection as authority.
    if not applied:
        return LauncherPromotion(grant['address'], arn, saved['unique_id'], boundary, broker,
                                 after['name'], before['policy'], after['policy'])


def verify(values, prepared, *, output_changes=None, resource_changes=(), resource_drift=(), applied=False):
    """Check the inventory and return a request specification only for a promotion plan."""
    from application_release_apply import state_resources

    target = prepared['resolved']['configuration']
    manifest = target['broker_artifact']['manifest']
    selected = target[SELECTION]
    inventory = manifest['inventory']['jobs']
    outputs = values['outputs']
    cluster = outputs['foundation']['value']['ecs']['cluster_arn']
    rm.require(cluster == manifest['build_catalog']['cluster_arn'], 'PLANNED_FOUNDATION_NETWORK_CHANGED')
    rm.require(prepared['inputs'].get(SELECTION) == selected
               and outputs.get(OUTPUT, {}).get('value') == selected,
               'LAUNCHER_SELECTION_CHANGED')
    change = (output_changes or {}).get('jobs', {})
    jobs = outputs.get('jobs', {}).get('value')
    if jobs is None and not applied:
        # Terraform can omit the entire composite output when only the new
        # revision is unknown. Its after image retains the known identities.
        jobs = change.get('after')
    rm.require(isinstance(jobs, dict) and jobs.keys() == selected.keys() == inventory.keys(),
               'PLANNED_JOB_IDENTITIES_CHANGED')
    policies, mirrors, changes = _launcher_policies(state_resources(values['root_module']), inventory, resource_changes, cluster)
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
        rm.require(_policy_revision(_document(policies[key]['values']), binding, cluster) == revision,
                   'LAUNCHER_POLICY_CHANGED')
    return _promotion(target, policies, mirrors, changes, cluster, resource_changes, output_changes, resource_drift, applied)

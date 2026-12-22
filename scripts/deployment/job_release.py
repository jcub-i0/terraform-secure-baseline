"""Job preconditions shared by protected application and foundation releases.

This helper grants no authority and owns no records. The workflow supplies protected
registries; the coordinator checks live records and commits the returned conditions
alongside its existing ownership writes. Missing tables require first-use evidence,
not a claim of transactional absence or drain.
"""
from copy import deepcopy
from datetime import datetime, timezone

import job_admission as admission
import release_coordinator as rc
import release_manifest as rm


def entries(raw):
    value = rm.json_bytes(raw)
    rm.fields(value, 'schema_version targets', 'INVALID_JOB_REGISTRY')
    rm.require(type(value['schema_version']) is int and value['schema_version'] == 1
               and isinstance(value['targets'], dict), 'INVALID_JOB_REGISTRY')
    return value['targets']


def select(selected, applications, controllers, policies, *, foundation=False):
    target = selected['resolved']['configuration']
    apps, controls, rules = entries(applications), entries(controllers), entries(policies)
    chosen = {k: v for k, v in apps.items() if v['environment'] == target['environment']} if foundation else {
        selected['resolved']['id']: target}
    result = []
    for identifier, app in sorted(chosen.items()):
        rm._target(app)
        rm.require(all(app[k] == target[k] for k in ('cloud_name', 'environment', 'account_id', 'region', 'coordination')),
                   'JOB_COORDINATION_SCOPE_CHANGED')
        policy, controller = rules[identifier], controls[identifier]
        policy_valid(policy)
        partition = target['coordination']['table_arn'].split(':')[1]
        prefix = f"arn:{partition}:dynamodb:{app['region']}:{app['account_id']}:table/{app['cloud_name']}-{app['environment']}-{app['application_id']}"
        key_prefix = f"arn:{partition}:kms:{app['region']}:{app['account_id']}:key/"
        tables = {kind: {'table_arn': prefix + suffix, 'cmk_arn': controller[kind + '_cmk_arn']}
                  for kind, suffix in (('gate', '-job-admission-gate'), ('ledger', '-job-execution-ledger'))}
        rm.require(all(rc.text(t['cmk_arn']) and t['cmk_arn'].startswith(key_prefix)
                       and len(t['cmk_arn']) > len(key_prefix) and not any(c in t['cmk_arn'] for c in '*?')
                       for t in tables.values()), 'JOB_KEY_SCOPE_CHANGED')
        rm.require(policy['mode'] != 'FIRST_INSTALL' or 'broker_artifact' not in app, 'BOOTSTRAP_PACKAGE_FORBIDDEN')
        result.append({'kind': 'foundation' if foundation else 'application', 'target_id': identifier, 'scope': admission.scope(app), 'tables': tables, 'policy': deepcopy(policy)})
    rm.require(len({v['scope']['application_id'] for v in result}) == len(result), 'DUPLICATE_JOB_APPLICATION')
    return result


def load(selected, root, *, foundation=False):
    return select(selected, (root / '.github/application-release/targets.json').read_bytes(),
                  (root / '.github/job-admission/targets.json').read_bytes(),
                  (root / '.github/job-release/targets.json').read_bytes(), foundation=foundation)


def policy_valid(policy, *, now=None):
    rm.require(isinstance(policy, dict) and policy.get('mode') in {'DRAINED', 'FIRST_INSTALL'}, 'INVALID_JOB_MODE')
    rm.fields(policy, 'mode' + (' evidence' if policy['mode'] == 'FIRST_INSTALL' else ''), 'INVALID_JOB_POLICY')
    if policy['mode'] == 'FIRST_INSTALL':
        evidence = policy['evidence']
        rm.fields(evidence, 'first_use history_intact writers_fenced provenance valid_until references', 'INVALID_FIRST_USE_EVIDENCE')
        rm.require(all(evidence[k] is True for k in ('first_use', 'history_intact', 'writers_fenced'))
                   and rc.text(evidence['provenance']) and isinstance(evidence['references'], list)
                   and evidence['references'], 'FIRST_USE_NOT_ESTABLISHED')
        for ref in evidence['references']:
            admission.reference(ref)
        expiry = datetime.fromisoformat(evidence['valid_until'])
        rm.require(expiry.tzinfo is not None, 'INVALID_EVIDENCE_EXPIRY')
        if now is not None:
            rm.require(expiry > now, 'FIRST_USE_EVIDENCE_EXPIRED')


def validate(requirements, scope):
    rm.require(isinstance(requirements, list), 'JOB_REQUIREMENTS_REQUIRED')
    seen = set()
    for proof in requirements:
        rm.fields(proof, 'scope target_id policy_sha256 mode tables initialization_id closure_id gate_revision gate_sha256 evidence',
                  'INVALID_JOB_REQUIREMENT')
        rm.fields(proof['scope'], 'application_id environment account_id region', 'INVALID_JOB_SCOPE')
        app = proof['scope']['application_id']
        rm.require(rc.text(app) and app not in seen and all(proof['scope'][k] == scope[k]
                   for k in ('environment', 'account_id', 'region')) and rc.text(proof['target_id'])
                   and rc.is_digest(proof['policy_sha256']), 'JOB_SCOPE_CHANGED')
        seen.add(app)
        rm.require(proof['mode'] in {'DRAINED', 'FIRST_INSTALL'}, 'INVALID_JOB_MODE')
        rm.fields(proof['tables'], 'gate ledger', 'INVALID_JOB_TABLES')
        prefix = ':'.join(scope['table_arn'].split(':')[:5]) + ':table/'
        for table in proof['tables'].values():
            rm.fields(table, 'table_arn table_id', 'INVALID_JOB_TABLE')
            rm.require(rc.text(table['table_arn']) and table['table_arn'].startswith(prefix)
                       and not any(c in table['table_arn'] for c in '*?')
                       and (rc.text(table['table_id']) or table['table_id'] is None), 'JOB_TABLE_SCOPE_CHANGED')
        if proof['mode'] == 'DRAINED':
            rm.require(all(rc.is_digest(proof[k]) for k in ('initialization_id', 'closure_id', 'gate_sha256'))
                       and rc.integer(proof['gate_revision']) and proof['evidence'] is None
                       and all(rc.text(t['table_id']) for t in proof['tables'].values()), 'INVALID_DRAIN_PROOF')
        else:
            rm.require(all(proof[k] is None for k in ('initialization_id', 'closure_id', 'gate_revision', 'gate_sha256'))
                       and proof['tables']['ledger']['table_id'] is None, 'INVALID_BOOTSTRAP_PROOF')
            policy_valid({'mode': 'FIRST_INSTALL', 'evidence': proof['evidence']})


def table_identity(client, expected, *, first_install):
    try:
        table = client.describe_table(TableName=expected['table_arn'])['Table']
    except Exception as error:
        if first_install and getattr(error, 'response', {}).get('Error', {}).get('Code') == 'ResourceNotFoundException':
            return {'table_arn': expected['table_arn'], 'table_id': None}
        raise rc.StoreReadError('JOB_TABLE_UNAVAILABLE') from error
    rm.require(table['TableArn'] == expected['table_arn'] and table['TableStatus'] == 'ACTIVE'
               and rc.text(table['TableId']) and table['SSEDescription']['KMSMasterKeyArn'] == expected['cmk_arn']
               and not table.get('RestoreSummary'), 'JOB_TABLE_IDENTITY_CHANGED')
    if first_install:
        page = client.scan(TableName=table['TableArn'], ConsistentRead=True, Limit=1,
                           ProjectionExpression='pk', Select='SPECIFIC_ATTRIBUTES')
        rm.require(page['Items'] == [] and not page.get('LastEvaluatedKey'), 'EXISTING_OR_INCOMPLETE_JOB_HISTORY')
    return {'table_arn': table['TableArn'], 'table_id': table['TableId']}


def observe(specs, client, *, now=None):
    now = now or datetime.now(timezone.utc)
    proofs, checks = [], []
    for spec in specs:
        policy_valid(spec['policy'], now=now)
        first = spec['policy']['mode'] == 'FIRST_INSTALL'
        tables = {k: table_identity(client, v, first_install=first) for k, v in spec['tables'].items()}
        proof = {'scope': deepcopy(spec['scope']), 'target_id': spec['target_id'], 'policy_sha256': rc.digest(spec),
                 'mode': spec['policy']['mode'], 'tables': tables, 'initialization_id': None, 'closure_id': None,
                 'gate_revision': None, 'gate_sha256': None, 'evidence': deepcopy(spec['policy'].get('evidence'))}
        if first:
            # Bootstrap is only before the first ledger is created. If creation
            # already succeeded, initialize the records; never bootstrap over it.
            rm.require(tables['ledger']['table_id'] is None, 'LEDGER_EXISTS_INITIALIZE_OR_RECOVER')
            rm.require(spec['kind'] == 'foundation' or tables['gate']['table_id'] is not None, 'FOUNDATION_GATE_REQUIRED')
            if tables['gate']['table_id'] is not None:
                checks.append({'ConditionCheck': {'TableName': tables['gate']['table_arn'],
                    'Key': {'pk': admission.typed(admission.keys(spec['scope'])['gate'])},
                    'ConditionExpression': 'attribute_not_exists(#pk)', 'ExpressionAttributeNames': {'#pk': 'pk'}}})
        else:
            snapshot = admission.DynamoStore(client, spec['scope'], tables).read('status')
            gate, accounting = snapshot['gate'], snapshot['accounting']
            admission.validate_gate(gate, spec['scope'], tables)
            admission.validate_accounting(accounting, gate, spec['scope'])
            rm.require(gate['state'] == 'CLOSED' and gate['closure']['phase'] == 'DRAINED'
                       and accounting['unresolved_launches'] == 0 and accounting['occupied_slots'] == 0, 'JOBS_NOT_DRAINED')
            proof.update(initialization_id=gate['initialization_id'], closure_id=gate['closure']['id'],
                         gate_revision=gate['revision'], gate_sha256=rc.digest(gate))
            checks.extend([admission.check(tables['gate']['table_arn'], gate),
                           admission.accounting_check(tables['ledger']['table_arn'], accounting, drained=True)])
        proofs.append(proof)
    return proofs, checks


def verify_selection(proofs, specs, scope):
    validate(proofs, scope)
    rm.require(len(proofs) == len(specs) and all(p['scope'] == s['scope'] and p['target_id'] == s['target_id']
               and p['policy_sha256'] == rc.digest(s) for p, s in zip(proofs, specs, strict=True)), 'JOB_INVENTORY_CHANGED')


def condition_reader(specs, client, scope, *, clock=None):
    def read(expected):
        verify_selection(expected, specs, scope)
        observed, checks = observe(specs, client, now=clock() if clock else None)
        rm.require(observed == expected, 'REVIEWED_JOB_SNAPSHOT_CHANGED')
        return checks
    return read


def coordinator_policy():
    # Only the admission workflow's dedicated open session needs the catalog.
    # One deny covers every registered gate, including transactional reads.
    return {'Version': '2012-10-17', 'Statement': [
        {'Effect': 'Allow', 'Action': '*', 'Resource': '*'},
        {'Effect': 'Deny', 'Action': ['dynamodb:GetItem', 'dynamodb:ConditionCheckItem'], 'Resource': '*',
         'Condition': {'ForAnyValue:StringEquals': {'dynamodb:LeadingKeys': [admission.CATALOG_KEY]}}}]}


def status_policy(selected, *, lifecycle=False):
    # Keep the read ceiling independent of the number of registered applications.
    reads = ['dynamodb:GetItem', 'dynamodb:DescribeTable', 'dynamodb:Scan',
             'kms:Decrypt', 'kms:DescribeKey', 'ssm:GetParameter']
    if lifecycle:
        reads.append('s3:GetObjectVersion')
    policy = coordinator_policy()
    policy['Statement'].insert(1, {'Effect': 'Deny', 'NotAction': reads, 'Resource': '*'})
    return policy


def check_application_inputs(target, requirements, inputs):
    validate(requirements, rm.scope(target))
    rm.require(len(requirements) == 1 and requirements[0]['scope'] == admission.scope(target), 'APPLICATION_JOB_REQUIREMENT_MISSING')
    proof = requirements[0]
    if proof['mode'] == 'FIRST_INSTALL':
        rm.require('broker_artifact' not in target and inputs.get('broker_lambda_package') is None, 'BOOTSTRAP_PACKAGE_FORBIDDEN')
    else:
        rm.require(inputs.get('admission_generation') == admission.generation(proof['scope'], proof['initialization_id'], proof['closure_id']),
                   'CLOSURE_GENERATION_CHANGED')


def plan_inventory(document, prepared, *, foundation):
    """Inspect only foundation-owned gate resources / application-owned ledger.

    Old and new plan values prevent a removed registration hiding an existing
    gate. Apply repeats this check against the exact saved plan. No app state is
    read by foundation; unregistered tables cannot be adopted through bootstrap.
    """
    from application_release_apply import state_resources, disabled_resources
    requirements = prepared['jobs']
    expected = {p['tables']['gate' if foundation else 'ledger']['table_arn'].rsplit('/', 1)[1]: p for p in requirements}
    seen, prior, planned = set(), set(), set()
    roots = (document.get('prior_state', {}).get('values', {}).get('root_module', {}),
                 document['planned_values']['root_module'])
    for index, root in enumerate(roots):
        resources = state_resources(root)
        if not foundation:
            disabled_resources(resources)
        for resource in resources:
            if resource.get('mode', 'managed') != 'managed' or resource['type'] != 'aws_dynamodb_table':
                continue
            name = resource['values'].get('name')
            suffix = '-job-admission-gate' if foundation else '-job-execution-ledger'
            if resource['address'].endswith('.admission_gate' if foundation else '.execution_ledger'):
                rm.require(isinstance(name, str) and name.endswith(suffix), 'UNKNOWN_JOB_TABLE_IDENTITY')
            if not isinstance(name, str) or not name.endswith(suffix):
                continue
            rm.require(name in expected, 'UNREGISTERED_JOB_TABLE_IN_PLAN')
            seen.add(name)
            (prior if index == 0 else planned).add(name)
    # Foundation registration can precede creation, but the saved plan must still
    # account for every selected application's gate. Removal/replacement is not
    # normal first installation or ordinary coordinated Apply.
    rm.require(seen == set(expected) and planned == set(expected), 'JOB_PLAN_INVENTORY_CHANGED')
    first_creates = {name for name, proof in expected.items() if proof['mode'] == 'FIRST_INSTALL'
                     and proof['tables']['gate' if foundation else 'ledger']['table_id'] is None}
    rm.require(not first_creates & prior, 'FIRST_INSTALL_HAS_PRIOR_HISTORY')
    created = set()
    for change in document.get('resource_changes', []):
        name = (change['change'].get('before') or {}).get('name') or (change['change'].get('after') or {}).get('name')
        if change['type'] == 'aws_dynamodb_table' and name in expected:
            actions = change['change']['actions']
            if actions == ['create'] and change['change'].get('before') is None:
                created.add(name)
            rm.require('delete' not in actions, 'JOB_TABLE_RETIREMENT_REQUIRES_RECOVERY')
            if expected[name]['mode'] == 'FIRST_INSTALL' and expected[name]['tables']['gate' if foundation else 'ledger']['table_id'] is None:
                rm.require(change['change'].get('before') is None and actions == ['create'], 'FIRST_INSTALL_REQUIRES_CREATION')
    rm.require(first_creates <= created, 'FIRST_INSTALL_REQUIRES_CREATION')
    if not foundation and any(p['mode'] == 'FIRST_INSTALL' for p in requirements):
        rm.require(not any(r['type'] == 'aws_lambda_function' for r in state_resources(document['planned_values']['root_module'])),
                   'BOOTSTRAP_PACKAGE_FORBIDDEN')

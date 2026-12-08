"""Independent writer quarantine and version-pinned recovery source production.

IAM installation observations are not proof of effective quiescence. No function
here opens admission, repairs a ledger, removes a fence or retries a launch.
"""
from datetime import datetime, timezone
from urllib.parse import quote

import broker_artifact as artifact
import job_admission as gates
import job_recovery as recovery
import release_coordinator as rc
import release_manifest as rm

COMMANDS = {'inspect', 'fence', 'publish-source'}
MAX_BYTES = 1024 * 1024


def policy_arn(target):
    return f"arn:{target['coordination']['table_arn'].split(':')[1]}:iam::aws:policy/AWSDenyAll"


def inventory(selected):
    target, policy = selected['resolved']['configuration'], selected['operator']
    value = policy['inventory']
    rm.fields(value, 'writers retained_authorities downstream_operations', 'INVALID_WRITER_INVENTORY')
    prefix = f"arn:{target['coordination']['table_arn'].split(':')[1]}:iam::{target['account_id']}:role/"
    roles = value['writers']
    rm.require(isinstance(roles, list) and roles, 'WRITERS_REQUIRED')
    arns = []
    for role in roles:
        rm.fields(role, 'arn role_id kind credential_paths resources', 'INVALID_WRITER')
        rm.require(rc.text(role['arn']) and role['arn'].startswith(prefix)
                   and not any(c in role['arn'] for c in '*?$') and role['role_id'].startswith('AROA')
                   and rc.text(role['kind']) and role['credential_paths'] and role['resources'], 'INVALID_WRITER')
        arns.append(role['arn'])
    rm.require(len(arns) == len(set(arns)) and not set(arns).intersection(policy['roles'].values()), 'SHARED_FENCING_AUTHORITY')
    # Foundation and every registered application deployer can mutate the protected
    # resources. They cannot be silently omitted from an environment recovery fence.
    mandatory = {target['execution'][k] for k in ('plan_role_arn', 'apply_role_arn')}
    mandatory.add(target['artifacts']['upload_role_arn'])
    for app in selected['applications'].values():
        mandatory.update(app['execution'][k] for k in ('plan_role_arn', 'apply_role_arn'))
        mandatory.add(app['artifacts']['upload_role_arn'])
    rm.require(mandatory <= set(arns), 'MISSING_DEPLOYMENT_WRITER')
    rm.require(isinstance(value['retained_authorities'], list) and value['retained_authorities']
               and isinstance(value['downstream_operations'], list) and value['downstream_operations'], 'RECOVERY_AUTHORITY_ASSESSMENT_REQUIRED')
    retained = set()
    for role in value['retained_authorities']:
        rm.fields(role, 'arn role_id purpose', 'INVALID_RETAINED_AUTHORITY')
        rm.require(role['arn'].startswith(prefix) and not any(c in role['arn'] for c in '*?$')
                   and role['role_id'].startswith('AROA') and rc.text(role['purpose']), 'INVALID_RETAINED_AUTHORITY')
        retained.add(role['arn'])
    rm.require(len(retained) == len(value['retained_authorities']) and not retained.intersection(arns), 'AMBIGUOUS_RETAINED_AUTHORITY')
    return value


def inspect_roles(selected, iam):
    observations = []
    target = selected['resolved']['configuration']
    for entry in sorted(inventory(selected)['writers'], key=lambda v: (v['arn'] != target['execution']['apply_role_arn'], v['arn'])):
        name = entry['arn'].rsplit('/', 1)[1]
        role = iam.get_role(RoleName=name)['Role']
        rm.require(role['Arn'] == entry['arn'] and role['RoleId'] == entry['role_id'], 'WRITER_INCARNATION_CHANGED')
        attached, marker = [], None
        for _ in range(20):
            page = iam.list_attached_role_policies(RoleName=name, **({'Marker': marker} if marker else {}))
            attached += [v['PolicyArn'] for v in page['AttachedPolicies']]
            if not page.get('IsTruncated'):
                break
            marker = page['Marker']
        else:
            raise ValueError('Incomplete policy inventory')
        observations.append({'arn': role['Arn'], 'role_id': role['RoleId'],
                             'attached': policy_arn(target) in attached})
    # Retained authorities remain trusted, but replacement cannot silently reuse
    # the earlier assessment about which identities were allowed to remain active.
    for entry in inventory(selected)['retained_authorities']:
        role = iam.get_role(RoleName=entry['arn'].rsplit('/', 1)[1])['Role']
        rm.require(role['Arn'] == entry['arn'] and role['RoleId'] == entry['role_id'], 'RETAINED_AUTHORITY_CHANGED')
    return observations


def control_snapshot(selected, dynamodb):
    target = selected['resolved']['configuration']
    reads = [(target['coordination']['table_arn'], 'ENVIRONMENT')]
    for app in selected['applications'].values():
        prefix = app['coordination']['table_arn'].rsplit('/', 1)[0] + '/'
        name = f"{app['cloud_name']}-{app['environment']}-{app['application_id']}"
        keys = gates.keys(app)
        reads += [(prefix + name + '-job-admission-gate', keys['gate']),
                  (prefix + name + '-job-execution-ledger', keys['accounting'])]
    result = []
    for arn, pk in reads:
        try:
            table = dynamodb.describe_table(TableName=arn)['Table']
        except Exception as error:
            if getattr(error, 'response', {}).get('Error', {}).get('Code') != 'ResourceNotFoundException':
                raise
            # An explicitly reviewed absent table may still need its creators
            # fenced. Absence does not prove intact history or first installation.
            result.append({'table_arn': arn, 'table_id': None, 'restored': None, 'pk': pk, 'value': None})
            continue
        rm.require(table['TableArn'] == arn and table['TableStatus'] == 'ACTIVE' and rc.text(table['TableId']),
                   'TABLE_IDENTITY_CHANGED')
        item = dynamodb.get_item(TableName=arn, Key={'pk': {'S': pk}}, ConsistentRead=True).get('Item')
        value = recovery.plain_item(item) if item else None
        result.append({'table_arn': arn, 'table_id': table['TableId'], 'restored': bool(table.get('RestoreSummary')), 'pk': pk, 'value': value})
    return result


def evidence_valid(selected, execution, command, evidence, now):
    rm.fields(evidence, 'schema_version command scope inventory_sha256 control_sha256 valid_until references source', 'INVALID_FENCING_EVIDENCE')
    target = selected['resolved']['configuration']
    scope = {k: target[k] for k in ('environment', 'account_id', 'region')}
    rm.require(type(evidence['schema_version']) is int and evidence['schema_version'] == 1
               and evidence['command'] == command and evidence['scope'] == scope
               and evidence['inventory_sha256'] == rc.digest(inventory(selected))
               and execution['actor_id'] in selected['operator']['authorized_user_ids'], 'FENCING_EVIDENCE_CHANGED')
    expiry = datetime.fromisoformat(evidence['valid_until'].replace('Z', '+00:00'))
    rm.require(expiry.tzinfo is not None and now < expiry, 'FENCING_EVIDENCE_EXPIRED')
    rm.require(evidence['references'], 'SUPPORTING_REFERENCES_REQUIRED')
    for reference in evidence['references']:
        gates.reference(reference)
    rm.require((command == 'fence' and evidence['source'] is None)
               or (command == 'publish-source' and isinstance(evidence['source'], dict)), 'INVALID_SOURCE_SELECTION')


def candidate(selected, execution, command, evidence, roles, controls, now):
    rm.require(command in COMMANDS - {'inspect'}, 'INVALID_MUTATION')
    evidence_valid(selected, execution, command, evidence, now)
    for control in controls:
        if control['pk'].startswith('gate:') and control['value'] is not None:
            rm.require(control['value']['state'] == 'CLOSED', 'CLOSE_ADMISSION_BEFORE_FENCING')
        if command == 'publish-source':
            rm.require(control['table_id'] is not None and control['value'] is not None, 'PUBLICATION_REQUIRES_CONTROL_RECORDS')
    rm.require(evidence['control_sha256'] == rc.digest(controls), 'CONTROL_STATE_CHANGED')
    return {'schema_version': 1, 'execution_allowed': False, 'command': command,
            'selection_sha256': rc.digest(selected), 'inventory_sha256': rc.digest(inventory(selected)),
            'evidence_sha256': rc.digest(evidence), 'controls': controls, 'roles': roles,
            'execution': {k: execution[k] for k in ('repository', 'workflow_ref', 'workflow_sha', 'commit_sha', 'run_id', 'run_attempt', 'actor_id')}}


def retained(selected, execution, name, value, s3):
    target = selected['resolved']['configuration']
    key = f"job-fencing-evidence/{target['environment']}/{execution['run_id']}/1/{name}.json"
    return artifact.put_version(s3, target['artifacts'], key, rc.canonical(value), 'application/json')


def reference(value):
    return {'uri': f"s3://{value['bucket']}/{value['key']}?versionId={quote(value['version_id'], safe='')}", 'sha256': value['sha256']}


def read_version(s3, storage, ref, prefix):
    rm.fields(ref, 'bucket key version_id sha256', 'INVALID_EVIDENCE_VERSION')
    rm.require(ref['bucket'] == storage['bucket'] and rc.text(ref['key']) and ref['key'].startswith(prefix)
               and not any(c in ref['key'] for c in '*?$') and rc.text(ref['version_id'])
               and ref['version_id'] != 'null' and rc.is_digest(ref['sha256']), 'UNAPPROVED_EVIDENCE_VERSION')
    response = s3.get_object(Bucket=ref['bucket'], Key=ref['key'], VersionId=ref['version_id'])
    stream = response['Body']
    try:
        body = stream.read(MAX_BYTES + 1)
    finally:
        stream.close()
    rm.require(len(body) <= MAX_BYTES and response.get('VersionId') == ref['version_id']
               and response.get('ServerSideEncryption') == 'aws:kms' and response.get('SSEKMSKeyId') == storage['kms_key_id']
               and rm.sha256(body) == ref['sha256'], 'EVIDENCE_VERSION_CHANGED')
    return rm.json_bytes(body)


def install(selected, execution, packet, evidence, iam, dynamodb, s3, review, clock=lambda: datetime.now(timezone.utc)):
    expected = candidate(selected, execution, 'fence', evidence, inspect_roles(selected, iam), control_snapshot(selected, dynamodb), clock())
    rm.require(expected == packet, 'STALE_OR_SUBSTITUTED_PACKET')
    decision = retained(selected, execution, 'decision', {'candidate': packet, 'approval': review, 'evidence': evidence}, s3)
    outcomes = []
    status = 'INSTALLATION_COMPLETE'
    for entry in packet['roles']:
        outcome = {**entry, 'status': 'NOT_ATTEMPTED'}
        try:
            evidence_valid(selected, execution, 'fence', evidence, clock())
            rm.require(control_snapshot(selected, dynamodb) == packet['controls'], 'CONTROL_STATE_CHANGED')
            role = iam.get_role(RoleName=entry['arn'].rsplit('/', 1)[1])['Role']
            rm.require(role['Arn'] == entry['arn'] and role['RoleId'] == entry['role_id'], 'WRITER_INCARNATION_CHANGED')
            if not entry['attached']:
                outcome['status'] = 'UNKNOWN'
                response = iam.attach_role_policy(RoleName=role['RoleName'], PolicyArn=policy_arn(selected['resolved']['configuration']))
                outcome['aws_request_id'] = response.get('ResponseMetadata', {}).get('RequestId')
            current = inspect_roles(selected, iam)
            rm.require(any(v['arn'] == entry['arn'] and v['attached'] for v in current), 'INSTALLATION_NOT_OBSERVED')
            outcome['status'] = 'ATTACHMENT_OBSERVED'
        except Exception:
            status = 'PARTIAL_OR_UNKNOWN'
            outcomes.append(outcome)
            break
        outcomes.append(outcome)
    try:
        rm.require(control_snapshot(selected, dynamodb) == packet['controls']
                   and all(v['attached'] for v in inspect_roles(selected, iam)), 'FINAL_OBSERVATION_CHANGED')
    except Exception:
        status = 'PARTIAL_OR_UNKNOWN'
    result = {'schema_version': 1, 'execution_allowed': False, 'effective_quiescence_established': False,
              'status': status, 'decision': decision, 'selection_sha256': rc.digest(selected),
              'inventory_sha256': packet['inventory_sha256'], 'roles': outcomes,
              'observed_at': clock().isoformat()}
    try:
        result['receipt'] = retained(selected, execution, 'result', result, s3)
        result['receipt_retained'] = True
    except Exception:
        result['receipt_retained'] = False
    return result


def prepare_source(selected, evidence, dynamodb, s3, ecs):
    spec = evidence['source']
    rm.fields(spec, 'application_target request_pk kind capture fence_receipt executor_termination dispatch_resolution', 'INVALID_SOURCE_SPECIFICATION')
    app = selected['applications'][spec['application_target']]
    storage = selected['resolved']['configuration']['artifacts']
    recovery.request_key(spec['request_pk'])
    name = f"{app['cloud_name']}-{app['environment']}-{app['application_id']}"
    table = app['coordination']['table_arn'].rsplit('/', 1)[0] + '/' + name + '-job-execution-ledger'
    item = recovery.plain_item(dynamodb.get_item(TableName=table, Key={'pk': {'S': spec['request_pk']}}, ConsistentRead=True)['Item'])
    recovery.validate_request(item, app)
    fence = read_version(s3, storage, spec['fence_receipt'], f"job-fencing-evidence/{app['environment']}/")
    rm.require(fence['status'] == 'INSTALLATION_COMPLETE' and fence['inventory_sha256'] == rc.digest(inventory(selected))
               and fence['selection_sha256'] == rc.digest(selected), 'FENCE_RECEIPT_CHANGED')
    binding = {'scope': gates.scope(app), 'request_pk': item['pk'], 'attempt_id': item['attempt_id'],
               'owner_invocation_id': item['owner_invocation_id'], 'dispatch_id': item['dispatch_id'],
               'launcher_role_arn': rc.read_json(item['intent_json'])['launcher_role_arn'],
               'launch_sha256': rc.digest(rc.read_json(item['run_task_request_json']))}
    source = {'schema_version': 1, **binding, 'kind': spec['kind'], 'qualification': selected['operator']['qualification']}
    if spec['kind'] == 'TASK_STOPPED':
        rm.require(spec['capture'] is None and item.get('task_arn'), 'KNOWN_TASK_REQUIRED')
        launch = rc.read_json(item['run_task_request_json'])
        response = ecs.describe_tasks(cluster=launch['cluster'], tasks=[item['task_arn']])
        rm.require(response.get('ResponseMetadata', {}).get('HTTPStatusCode') == 200
                   and len(response.get('tasks', [])) == 1 and not response.get('failures'), 'AUTHENTICATED_TASK_REQUIRED')
        # Canonicalize SDK datetime values before the retained source is hashed.
        from evidence import canonical
        source['task'] = rm.json_bytes(canonical(response['tasks'][0]))
        source['observation_metadata'] = response['ResponseMetadata']
        recovery.observation('record-stopped', item, source)
    else:
        rm.require(spec['kind'] in {'RUN_TASK_RESPONSE', 'RUN_TASK_REJECTION', 'NOT_DISPATCHED'}, 'UNSUPPORTED_SOURCE_KIND')
        captured = read_version(s3, storage, spec['capture'], f"job-recovery-evidence/{app['application_id']}/captures/")
        recovery.evidence_binding(captured, item, app)
        rm.require(type(captured['schema_version']) is int and captured['schema_version'] == 1 and captured['kind'] == spec['kind'], 'CAPTURE_KIND_CHANGED')
        for field in ('response', 'launch_outcome', 'reason'):
            if field in captured:
                source[field] = captured[field]
        for field in ('executor_termination', 'dispatch_resolution'):
            gates.reference(spec[field])
        source['fence'] = {k: binding[k] for k in ('owner_invocation_id', 'dispatch_id')}
        source['fence'].update({k: spec[k] for k in ('executor_termination', 'dispatch_resolution')})
        source['capture'] = spec['capture']
        # This establishes source binding, not a recovery transition. The existing
        # recovery consumer still decides whether the actual outcome is conclusive.
    return source, rc.digest(item)


def source_approval_digest(source):
    """Bind approved source facts while retaining fresh observation metadata."""
    approved = dict(source)
    if source['kind'] == 'TASK_STOPPED':
        # Each DescribeTasks call has its own request ID and HTTP headers.
        # Keep these in the published source, outside the approval comparison.
        approved.pop('observation_metadata', None)
    return rc.digest(approved)


def publish(selected, execution, packet, evidence, iam, dynamodb, s3, ecs, review, clock=lambda: datetime.now(timezone.utc)):
    roles, controls = inspect_roles(selected, iam), control_snapshot(selected, dynamodb)
    expected = candidate(selected, execution, 'publish-source', evidence, roles, controls, clock())
    source, request_digest = prepare_source(selected, evidence, dynamodb, s3, ecs)
    expected.update(source_sha256=source_approval_digest(source), request_sha256=request_digest)
    rm.require(expected == packet and all(v['attached'] for v in roles), 'STALE_OR_UNFENCED_PUBLICATION')
    decision = retained(selected, execution, 'decision', {'candidate': packet, 'approval': review, 'evidence': evidence}, s3)
    evidence_valid(selected, execution, 'publish-source', evidence, clock())
    rm.require(control_snapshot(selected, dynamodb) == controls and inspect_roles(selected, iam) == roles, 'PUBLICATION_CONTEXT_CHANGED')
    source['publication'] = {'decision': decision, 'fence_receipt': evidence['source']['fence_receipt']}
    key = f"job-recovery-evidence/{source['scope']['application_id']}/sources/{execution['run_id']}/1/{rc.digest(source)}.json"
    body = rc.canonical(source)
    rm.require(len(body) <= MAX_BYTES, 'SOURCE_TOO_LARGE')
    version = artifact.put_version(s3, selected['resolved']['configuration']['artifacts'], key, body, 'application/json')
    result = {'schema_version': 1, 'execution_allowed': False, 'status': 'SOURCE_PUBLISHED', 'source': version, 'decision': decision}
    try:
        result['receipt'] = retained(selected, execution, 'result', result, s3)
        result['receipt_retained'] = True
    except Exception:
        result['receipt_retained'] = False
    return result

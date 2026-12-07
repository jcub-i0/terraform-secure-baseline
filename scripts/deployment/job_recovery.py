#!/usr/bin/env python3
"""Conditional repair of one execution obligation; never launch or stop a task.

The adapter authenticates selection, evidence provenance and protected approval.
Evidence references are reviewed claims, not cryptographic proof of AWS effects.
"""
from copy import deepcopy
from dataclasses import dataclass
import json
import re

import job_admission as gate_control
import release_coordinator as rc
import release_manifest as rm
from admission import _key, launch_matches
from completion import _completion_transaction
from dispatch import (LaunchObservation, LaunchOutcome, _ECS_REJECTIONS,
                      _response_observation, _slot_operation, _transaction)

COMMANDS = {'status', 'cancel-unclaimed', 'record-launch', 'resolve-no-launch', 'record-stopped'}
UNRESOLVED = {'REGISTERED', 'DISPATCHING', 'LAUNCH_UNKNOWN'}
TERMINAL = {'CANCELLED_BEFORE_DISPATCH', 'LAUNCH_REJECTED', 'TASK_STOPPED'}
require = gate_control.require


def typed_item(value):
    return {key: gate_control.typed(item) for key, item in value.items()}


def plain_item(value):
    from boto3.dynamodb.types import TypeDeserializer
    decode = TypeDeserializer().deserialize
    return {key: rc._plain(decode(item)) for key, item in value.items()}


def request_key(value):
    require(isinstance(value, str) and re.fullmatch(r'request:v1:[0-9a-f]{64}', value), 'INVALID_REQUEST_KEY')
    return value


def validate_request(item, target):
    require(isinstance(item, dict) and item.get('schema_version') == 1 and type(item['schema_version']) is int
            and item.get('record_type') == 'REQUEST', 'INVALID_REQUEST_RECORD')
    request_key(item['pk'])
    require(all(item[k] == target[k] for k in ('application_id', 'environment'))
            and all(rc.text(item[k]) for k in ('attempt_id', 'owner_invocation_id', 'job_key', 'admission_generation', 'catalog_sha256')),
            'REQUEST_SCOPE_CHANGED')
    require(item['pk'] == _key('request', target['application_id'], target['environment'], item['logical_producer_id'], item['request_key']),
            'REQUEST_IDENTITY_CHANGED')
    intent, launch = json.loads(item['intent_json']), json.loads(item['run_task_request_json'])
    require(launch_matches(intent, launch, item['attempt_id']) and intent['job_key'] == item['job_key']
            and intent['execution_policy'] == {'max_active_executions': 1, 'run_task_total_max_attempts': 1}
            and launch['count'] == 1, 'LAUNCH_IDENTITY_CHANGED')
    prefix = f"arn:{target['coordination']['table_arn'].split(':')[1]}:ecs:{target['region']}:{target['account_id']}:"
    require(launch['cluster'].startswith(prefix + 'cluster/') and launch['taskDefinition'].startswith(prefix + 'task-definition/'), 'FOREIGN_TASK_SCOPE')
    require(item['status'] in UNRESOLVED | TERMINAL | {'LAUNCH_ACCEPTED'}, 'INVALID_REQUEST_STATE')
    if item['status'] in {'REGISTERED', 'CANCELLED_BEFORE_DISPATCH'}:
        require('dispatch_id' not in item and 'task_arn' not in item, 'UNCLAIMED_HAS_DISPATCH')
    else:
        require(rc.text(item.get('dispatch_id')), 'MISSING_DISPATCH_ID')
    if item['status'] in UNRESOLVED | {'LAUNCH_REJECTED'}:
        require('task_arn' not in item and 'completion_observation_json' not in item, 'UNRESOLVED_HAS_TASK')
    if item['status'] in {'LAUNCH_ACCEPTED', 'LAUNCH_REJECTED', 'TASK_STOPPED'}:
        result = json.loads(item['launch_observation_json'])
        rejected = item['status'] == 'LAUNCH_REJECTED'
        require(result['outcome'] == ('REJECTED' if rejected else 'ACCEPTED')
                and result['task_arns'] == ([] if rejected else [item['task_arn']]), 'INVALID_RECORDED_OUTCOME')
        if item['status'] == 'TASK_STOPPED':
            terminal = json.loads(item['completion_observation_json'])
            require(all(terminal.get(k) == v for k, v in {'task_arn': item['task_arn'], 'cluster_arn': launch['cluster'],
                    'task_definition_arn': launch['taskDefinition'], 'last_status': 'STOPPED'}.items()), 'INVALID_TERMINAL_RECORD')
    if item['status'] == 'CANCELLED_BEFORE_DISPATCH':
        require(item['recovery_decision']['command'] == 'cancel-unclaimed' and rc.is_digest(item['recovery_decision']['decision_id']), 'INVALID_CANCELLATION')
        gate_control.reference(item['recovery_decision']['reference'])
    return intent, launch


def validate_snapshot(snapshot, target, tables, *, mutation=False):
    gate, accounting, environment = (snapshot[k] for k in ('gate', 'accounting', 'environment'))
    gate_control.validate_gate(gate, target, {k: tables[k] for k in ('gate', 'ledger')})
    gate_control.validate_accounting(accounting, gate, target)
    verifier = rc.Coordinator(rc.MemoryStore(), rc.TrustedContext(rm.scope(target), target['coordination']['parameter_name'], frozenset()), lambda _: None)
    verifier._environment(environment)
    if mutation:
        require(gate['state'] == 'CLOSED', 'GATE_NOT_CLOSED')
        require(environment['active_operation_id'] is None, 'DEPLOYMENT_OWNS_ENVIRONMENT')
        if gate['closure']['phase'] in {'FENCED', 'DRAINED'}:
            require(accounting['unresolved_launches'] == 0, 'FENCED_HISTORY_INCONSISTENT')
        if gate['closure']['phase'] == 'DRAINED':
            require(accounting['occupied_slots'] == 0, 'DRAINED_HISTORY_INCONSISTENT')
    item = snapshot.get('request')
    if item is not None:
        validate_request(item, target)


def task_identity(task, item, launch):
    prefix = launch['cluster'].rsplit(':', 1)[0] + ':task/'
    arn = task.get('taskArn', '')
    resource = arn[len(prefix):].split('/')
    require(arn.startswith(prefix) and resource[-1] and
            (len(resource) == 1 or len(resource) == 2 and resource[0] == launch['cluster'].rsplit('/', 1)[1])
            and task.get('clusterArn') == launch['cluster'] and task.get('taskDefinitionArn') == launch['taskDefinition'], 'TASK_IDENTITY_CHANGED')
    if 'startedBy' in launch:
        require(task.get('startedBy') == item['attempt_id'], 'TASK_CORRELATION_CHANGED')
    return arn


def evidence_binding(source, item, target):
    """Check reviewed source content. The protected adapter establishes provenance."""
    require(source['scope'] == gate_control.scope(target) and source['request_pk'] == item['pk']
            and source['attempt_id'] == item['attempt_id'] and source['owner_invocation_id'] == item['owner_invocation_id']
            and source['dispatch_id'] == item.get('dispatch_id')
            and source['launch_sha256'] == rc.digest(json.loads(item['run_task_request_json']))
            and source['launcher_role_arn'] == json.loads(item['intent_json'])['launcher_role_arn'], 'SOURCE_ATTEMPT_CHANGED')


def observation(command, item, source, live_task=None):
    launch = json.loads(item['run_task_request_json'])
    if command == 'record-launch':
        require(source['kind'] == 'RUN_TASK_RESPONSE', 'POSITIVE_LAUNCH_EVIDENCE_REQUIRED')
        accepted = _response_observation(source['response'], launch)
        require(accepted.outcome is LaunchOutcome.ACCEPTED and rc.text(accepted.aws_request_id), 'AMBIGUOUS_LAUNCH_EVIDENCE')
        require(live_task is not None and task_identity(live_task, item, launch) == accepted.task_arns[0], 'TASK_OBSERVATION_REQUIRED')
        return accepted
    if command == 'resolve-no-launch':
        if source['kind'] == 'RUN_TASK_RESPONSE':
            rejected = _response_observation(source['response'], launch)
            require(rejected.outcome is LaunchOutcome.REJECTED and rc.text(rejected.aws_request_id), 'CONCLUSIVE_REJECTION_REQUIRED')
            return rejected
        if source['kind'] == 'RUN_TASK_REJECTION':
            error = source['response']
            require(error['Error']['Code'] in _ECS_REJECTIONS and error['ResponseMetadata']['RetryAttempts'] == 0
                    and error['ResponseMetadata']['HTTPStatusCode'] in (400, 403) and not error.get('resourceIds')
                    and rc.text(error['ResponseMetadata']['RequestId']), 'CONCLUSIVE_REJECTION_REQUIRED')
            return LaunchObservation(LaunchOutcome.REJECTED, 'RECOVERED_REQUEST_REJECTION', error['ResponseMetadata']['RequestId'], 0, error['Error']['Code'])
        require(source['kind'] == 'NOT_DISPATCHED' and source['launch_outcome'] == 'NOT_ATTEMPTED'
                and source['reason'] in {'CLAIM_NOT_CONFIRMED', 'INVOCATION_ENDED_BEFORE_LAUNCH'}, 'POSITIVE_NON_DISPATCH_EVIDENCE_REQUIRED')
        return LaunchObservation(LaunchOutcome.REJECTED, 'RECOVERED_NOT_DISPATCHED')
    require(command == 'record-stopped', 'INVALID_OBSERVATION_COMMAND')
    task = live_task if live_task is not None else source['task']
    require(source['kind'] == 'TASK_STOPPED' and task_identity(task, item, launch) == item['task_arn']
            and task.get('lastStatus') == 'STOPPED', 'TERMINAL_EVIDENCE_REQUIRED')
    # A direct DescribeTasks observation is not represented as a forged ECS event.
    return {'task_arn': item['task_arn'], 'cluster_arn': launch['cluster'], 'task_definition_arn': launch['taskDefinition'],
            'last_status': 'STOPPED', 'evidence_source': 'DESCRIBE_TASKS' if live_task else 'RETAINED_TASK_OBSERVATION',
            'containers': [{'name': row['name'], 'exit_code': row.get('exitCode') if type(row.get('exitCode')) is int else None}
                           for row in task.get('containers', []) if isinstance(row, dict) and rc.text(row.get('name'))]}


def resolved(command, item):
    expected = {'cancel-unclaimed': 'CANCELLED_BEFORE_DISPATCH', 'record-launch': 'LAUNCH_ACCEPTED',
                'resolve-no-launch': 'LAUNCH_REJECTED', 'record-stopped': 'TASK_STOPPED'}[command]
    return item['status'] == expected or command == 'record-launch' and item['status'] == 'TASK_STOPPED'


def transition(command, snapshot, target, tables, decision, observation=None):
    """Build one transaction; complete prior records fence stale decisions/races."""
    validate_snapshot(snapshot, target, tables, mutation=True)
    item, accounting = snapshot['request'], snapshot['accounting']
    require(item is not None and not resolved(command, item), 'REQUEST_ALREADY_RESOLVED')
    ledger = tables['ledger']['table_arn']
    typed = typed_item(item)
    slot_pk = _key('slot', target['application_id'], target['environment'], item['job_key'])
    slot = {'TableName': ledger, 'Key': {'pk': gate_control.typed(slot_pk)}}
    account = {'TableName': ledger, 'Key': {'pk': gate_control.typed(accounting['pk'])}}
    if command == 'cancel-unclaimed':
        require(item['status'] == 'REGISTERED', 'DISPATCH_ALREADY_CLAIMED')
        actions = [{'Update': {'TableName': ledger, 'Key': {'pk': typed['pk']},
                              'UpdateExpression': 'SET #after = :after', 'ExpressionAttributeNames': {'#after': 'status'},
                              'ExpressionAttributeValues': {':after': {'S': 'CANCELLED_BEFORE_DISPATCH'}}}},
                   _slot_operation(slot, typed, release=True),
                   {'Update': account | {'UpdateExpression': 'ADD #pending :minus, #occupied :minus',
                                         'ExpressionAttributeNames': {'#pending': 'unresolved_launches', '#occupied': 'occupied_slots'},
                                         'ExpressionAttributeValues': {':minus': {'N': '-1'}}}}]
    elif command in {'record-launch', 'resolve-no-launch'}:
        require(item['status'] in {'DISPATCHING', 'LAUNCH_UNKNOWN'}, 'REQUEST_NOT_UNRESOLVED')
        require(observation is not None and observation.outcome is (LaunchOutcome.ACCEPTED if command == 'record-launch' else LaunchOutcome.REJECTED), 'INVALID_OUTCOME')
        actions = _transaction({'TableName': ledger, 'Item': typed}, slot, account, item['dispatch_id'], observation=observation)['TransactItems']
    else:
        require(command == 'record-stopped' and item['status'] == 'LAUNCH_ACCEPTED', 'TASK_NOT_RECORDED')
        lookup = snapshot.get('lookup')
        require(lookup == {'pk': _key('task', target['application_id'], target['environment'], item['task_arn']),
                           'schema_version': 1, 'record_type': 'TASK_LOOKUP', 'application_id': target['application_id'],
                           'environment': target['environment'], 'task_arn': item['task_arn'], 'request_pk': item['pk'],
                           'attempt_id': item['attempt_id'], 'dispatch_id': item['dispatch_id']}, 'LOOKUP_CHANGED')
        actions = _completion_transaction(ledger, typed, observation)['TransactItems']
        actions.append(gate_control.check(ledger, lookup))
    pending, occupied = accounting['unresolved_launches'], accounting['occupied_slots']
    require(pending >= 1 if command != 'record-stopped' else occupied > pending, 'ACCOUNTING_OBLIGATION_MISSING')
    for index, before in ((0, item), (2, accounting)):
        update = actions[index]['Update']
        condition = gate_control.condition(before)
        # Distinct aliases avoid collisions with the existing update expressions.
        update['ConditionExpression'] = condition['ConditionExpression']
        update.setdefault('ExpressionAttributeNames', {}).update(condition['ExpressionAttributeNames'])
        update.setdefault('ExpressionAttributeValues', {}).update(condition['ExpressionAttributeValues'])
        # Drop names/values belonging only to the replaced condition.
        expression = update['ConditionExpression'] + ' ' + update['UpdateExpression']
        for field in ('ExpressionAttributeNames', 'ExpressionAttributeValues'):
            update[field] = {k: v for k, v in update[field].items() if k in re.findall(r'[#:]\w+', expression)}
    request_update = actions[0]['Update']
    request_update['UpdateExpression'] += ', #recovery = :recovery'
    request_update['ExpressionAttributeNames']['#recovery'] = 'recovery_decision'
    request_update['ExpressionAttributeValues'][':recovery'] = gate_control.typed(decision)
    return actions + [gate_control.check(tables['gate']['table_arn'], snapshot['gate']),
                      gate_control.check(tables['coordination']['table_arn'], snapshot['environment'])]


class DynamoStore(gate_control.DynamoStore):
    def read(self, command='status', identifier=None):
        pairs = [('gate', self.tables['gate']['table_arn'], gate_control.keys(self.target)['gate']),
                 ('accounting', self.tables['ledger']['table_arn'], gate_control.keys(self.target)['accounting']),
                 ('environment', self.tables['coordination']['table_arn'], 'ENVIRONMENT')]
        first = None
        try:
            if identifier:
                request_key(identifier)
                reply = self.client.get_item(TableName=self.tables['ledger']['table_arn'], Key={'pk': {'S': identifier}}, ConsistentRead=True)
                first = plain_item(reply['Item'])
                validate_request(first, self.target)
                pairs += [('request', self.tables['ledger']['table_arn'], identifier),
                          ('slot', self.tables['ledger']['table_arn'], _key('slot', self.target['application_id'], self.target['environment'], first['job_key']))]
                if first.get('task_arn'):
                    pairs += [('lookup', self.tables['ledger']['table_arn'], _key('task', self.target['application_id'], self.target['environment'], first['task_arn']))]
            reply = self.client.transact_get_items(TransactItems=[{'Get': {'TableName': table, 'Key': {'pk': {'S': key}}}} for _, table, key in pairs])
            require(len(reply['Responses']) == len(pairs), 'INCOMPLETE_SNAPSHOT')
            result = {name: plain_item(row['Item']) if row.get('Item') else None for (name, _, _), row in zip(pairs, reply['Responses'], strict=True)}
            require(first is None or result['request'] == first, 'REQUEST_CHANGED_DURING_READ')
            return result
        except Exception as error:
            raise rc.StoreReadError('RECOVERY_SNAPSHOT_UNAVAILABLE') from error

    def discover(self, cursor=None, *, pages=10):
        """Bounded projection across every generation; never evidence of drain."""
        if cursor is not None:
            require(set(cursor) == {'pk'} and set(cursor['pk']) == {'S'} and
                    re.fullmatch(r'(request|slot|accounting|task):v1:[0-9a-f]{64}', cursor['pk']['S']), 'INVALID_DISCOVERY_CURSOR')
        rows = []
        for _ in range(pages):
            params = {'TableName': self.tables['ledger']['table_arn'], 'ConsistentRead': True, 'Limit': 100,
                      'ProjectionExpression': '#pk, #kind, #status, #attempt, #job, #generation, #task', 'Select': 'SPECIFIC_ATTRIBUTES',
                      'ExpressionAttributeNames': dict(zip(('#pk', '#kind', '#status', '#attempt', '#job', '#generation', '#task'),
                                                         ('pk', 'record_type', 'status', 'attempt_id', 'job_key', 'admission_generation', 'task_arn')))}
            if cursor:
                params['ExclusiveStartKey'] = cursor
            response = self.client.scan(**params)
            for raw in response['Items']:
                item = plain_item(raw)
                if item.get('record_type') == 'REQUEST' and item.get('status') not in TERMINAL:
                    rows.append(item)
            cursor = response.get('LastEvaluatedKey') or None
            if cursor is None:
                break
        return {'requests': rows, 'next_cursor': cursor, 'scan_complete': cursor is None, 'establishes_drain': False}


@dataclass(frozen=True)
class TrustedContext:
    target: dict
    tables: dict
    command: str
    decision_id: str
    evidence_reference: dict
    expected_snapshot_sha256: str


def execute(store, context, identifier, observed=None):
    result = {'schema_version': 1, 'execution_allowed': False, 'command': context.command, 'request_pk': identifier,
              'decision_id': context.decision_id, 'status': 'ERROR', 'reason': 'RECOVERY_SNAPSHOT_UNAVAILABLE'}
    try:
        snapshot = store.read(context.command, identifier)
        validate_snapshot(snapshot, context.target, context.tables, mutation=True)
        item = snapshot['request']
        # Only the exact retained decision is idempotent here. Other resolutions
        # require a new inspection; they cannot be silently adopted.
        previous = item.get('recovery_decision', {})
        if resolved(context.command, item) and previous.get('decision_id') == context.decision_id and previous.get('command') == context.command:
            result.update(status='ALREADY_RESOLVED', reason='EXACT_DECISION_ALREADY_RECORDED')
            return result
        require(rc.digest(snapshot) == context.expected_snapshot_sha256, 'RECOVERY_SNAPSHOT_CHANGED')
        gate_control.reference(context.evidence_reference)
        actions = transition(context.command, snapshot, context.target, context.tables,
                             {'command': context.command, 'decision_id': context.decision_id, 'reference': context.evidence_reference}, observed)
        store.commit(actions)
        result.update(status='COMMITTED', reason='CONDITIONAL_RECOVERY_ACKNOWLEDGED')
    except rc.StoreUncertain:
        result.update(status='UNCERTAIN', reason='WRITE_ACKNOWLEDGEMENT_UNKNOWN')
    except rc.StoreRejected:
        result.update(status='REJECTED', reason='CONDITIONAL_WRITE_REJECTED')
    except rc.StoreReadError:
        pass
    except (gate_control.Rejected, rm.ManifestError) as error:
        result.update(status='REJECTED', reason=str(error))
    except (KeyError, TypeError, ValueError, AttributeError):
        result.update(status='ERROR', reason='INVALID_RECOVERY_INPUT_OR_RECORD')
    return result

#!/usr/bin/env python3
"""Conditional job-gate transitions. Trusted context is verified by the adapter.

This module creates no AWS clients, grants no dispatch authority and never repairs
execution history. The gate and accounting keys remain broker storage format v1.
"""

from copy import deepcopy
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
import sys

import release_coordinator as rc
import release_manifest as rm

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'modules/ecs_job_broker/lambda'))
from admission import _key

COMMANDS = {'status', 'initialize-closed', 'close', 'mark-fenced', 'mark-drained', 'open'}
CATALOG_KEY = 'catalog:v1:current'
GATE_FIELDS = set(('pk schema_version record_type state admission_generation catalog_sha256 execution_ledger_arn '
                   'scope initialization_id tables revision approval_binding closure last_decision updated_at').split())
ACCOUNTING_FIELDS = set('pk schema_version record_type scope initialization_id unresolved_launches occupied_slots'.split())
APPROVAL_FIELDS = set(('foundation deployment_operation_id deployment_binding_sha256 deployment_workflow_sha '
                       'source_revision application_target_sha256 promotion_sha256 package admission_generation '
                       'catalog_sha256 qualification_reference').split())


class Rejected(ValueError):
    pass


def require(condition, reason):
    if not condition:
        raise Rejected(reason)


def scope(target):
    return {k: target[k] for k in ('application_id', 'environment', 'account_id', 'region')}


def generation(scope, initialization_id, closure_id):
    return rc.digest({'schema_version': 1, 'purpose': 'job-admission-generation',
                      'scope': scope, 'initialization_id': initialization_id, 'closure_id': closure_id})


def next_generation(gate):
    require(gate['state'] == 'CLOSED' and gate['closure'] is not None, 'GATE_NOT_CLOSED')
    return generation(gate['scope'], gate['initialization_id'], gate['closure']['id'])


def keys(target):
    return {kind: _key(kind, target['application_id'], target['environment']) for kind in ('gate', 'accounting')}


def reference(value):
    require(isinstance(value, dict) and set(value) == {'uri', 'sha256'}
            and rc.text(value['uri']) and rc.is_digest(value['sha256']), 'INVALID_EVIDENCE_REFERENCE')


def identity(value):
    require(isinstance(value, dict) and set(value) == {'table_arn', 'table_id'}
            and all(rc.text(v) for v in value.values()), 'INVALID_TABLE_IDENTITY')


def approval_record(value):
    require(isinstance(value, dict) and set(value) == APPROVAL_FIELDS, 'INVALID_APPROVAL_BINDING')
    for key in ('deployment_operation_id', 'deployment_binding_sha256', 'application_target_sha256', 'promotion_sha256', 'catalog_sha256'):
        require(rc.is_digest(value[key]), 'INVALID_APPROVAL_BINDING')
    require(rc.is_digest(value['source_revision'], 40) and rc.is_digest(value['deployment_workflow_sha'], 40)
            and rc.text(value['admission_generation']), 'INVALID_APPROVAL_BINDING')
    package = value['package']
    require(isinstance(package, dict) and set(package) == {'bucket', 'key', 'version_id', 'sha256'}
            and all(rc.text(package[k]) for k in ('bucket', 'key', 'version_id'))
            and package['version_id'] != 'null' and rc.is_digest(package['sha256']), 'INVALID_APPROVAL_BINDING')
    reference(value['qualification_reference'])


def release_catalog(target, gate, release):
    """Only generation and selected revisions can vary within a v2 package."""
    from broker_artifact import promoted_inputs
    from job_launchers import SELECTION

    manifest = target['broker_artifact']['manifest']
    generation_id = next_generation(gate)
    try:
        promoted_inputs(target, {'revision': release['source_revision']}, release['foundation'],
                        generation_id, target_id=release['target_id'], proof=release['jobs'][0])
    except rm.ManifestError as error:
        raise Rejected(str(error)) from error
    if manifest['schema_version'] == 1:
        return generation_id, manifest['catalog_sha256']
    catalog = deepcopy(manifest['build_catalog'])
    catalog['admission_generation'] = generation_id
    for job, arn in target[SELECTION].items():
        catalog['jobs'][job]['binding']['task_definition_arn'] = arn
    return generation_id, rc.digest(catalog)


def expected_approval(target, snapshot, verifier, identifier, qualification):
    """Reconstruct the deployment binding at review and again before the write."""
    environment, operation, gate = snapshot['environment'], snapshot['operation'], snapshot['gate']
    require(environment is not None and operation is not None, 'RELEASE_HISTORY_MISSING')
    verifier._environment(environment)
    verifier._operation(operation, identifier)
    release = operation['binding']
    require(release['schema_version'] == 2 and len(release['jobs']) == 1, 'DEPLOYMENT_JOB_PROOF_REQUIRED')
    proof = release['jobs'][0]
    require(gate is not None and gate['state'] == 'CLOSED' and gate['closure']['phase'] == 'DRAINED'
            and proof['scope'] == scope(target) and proof['target_id'] == release['target_id']
            and proof['mode'] == 'DRAINED' and proof['tables'] == gate['tables']
            and proof['initialization_id'] == gate['initialization_id'] and proof['closure_id'] == gate['closure']['id']
            and proof['gate_revision'] == gate['revision'] and proof['gate_sha256'] == rc.digest(gate),
            'DEPLOYMENT_CLOSURE_CHANGED')
    foundation = {'eligibility_epoch': environment['eligibility_epoch'], 'publication': environment['publication']}
    require(environment['eligibility'] == 'ELIGIBLE' and environment['active_operation_id'] is None
            and release['foundation'] == foundation, 'FOUNDATION_NOT_ELIGIBLE')
    require(environment.get('job_execution_claims', {}).get(target['application_id']) == identifier,
            'DEPLOYMENT_NOT_CURRENT')
    executor, evidence = release['executor'], operation['evidence']
    require(operation['state'] == 'COMPLETED' and operation['outcome'] == 'SUCCEEDED'
            and release['kind'] == 'application' and release['mode'] == 'apply'
            and executor['repository'] == target['execution']['repository']
            and executor['workflow_ref'] == target['execution']['workflow_ref']
            and executor['job'] == target['execution']['apply_job'] and executor['run_attempt'] == 1
            and release['backend'] == {k: target['backend'][k] for k in ('bucket', 'key', 'region', 'workspace')}
            and evidence['execution_status'] == 'COMPLETED' and type(evidence['terraform_exit_code']) is int
            and evidence['terraform_exit_code'] == 0 and evidence['acceptance'] == 'PASSED', 'DEPLOYMENT_NOT_ACCEPTED')
    reference(qualification)
    generation_id, digest = release_catalog(target, gate, release)
    promotion = target['broker_artifact']
    return {'foundation': foundation, 'deployment_operation_id': identifier,
            'deployment_binding_sha256': operation['binding_sha256'], 'deployment_workflow_sha': executor['workflow_sha'],
            'source_revision': release['source_revision'], 'application_target_sha256': rc.digest(target),
            'promotion_sha256': rc.digest(promotion), 'package': promotion['receipt']['package'],
            'admission_generation': generation_id, 'catalog_sha256': digest, 'qualification_reference': qualification}


def catalog_record(gate, binding, proofs, catalog_json):
    """Expected independent record for this exact opening. Does not publish it."""
    require(isinstance(catalog_json, str) and rm.sha256(catalog_json.encode()) == binding['catalog_sha256'],
            'CATALOG_CONTENT_CHANGED')
    return {
        'pk': CATALOG_KEY, 'schema_version': 1, 'record_type': 'APPROVED_CATALOG', 'state': 'APPROVED',
        'initialization_id': gate['initialization_id'], 'execution_ledger_arn': gate['execution_ledger_arn'],
        'gate_revision': gate['revision'] + 1, 'admission_generation': binding['admission_generation'],
        'catalog_json': catalog_json, 'catalog_sha256': binding['catalog_sha256'],
        'approval_sha256': rc.digest(binding), 'proof_sha256': rc.digest(proofs),
    }


def verify_catalog(snapshot, binding):
    row = snapshot.get('catalog')
    require(isinstance(row, dict), 'INDEPENDENT_CATALOG_APPROVAL_REQUIRED')
    expected = catalog_record(snapshot['gate'], binding, snapshot['operation']['binding']['jobs'], row.get('catalog_json'))
    # Canonical comparison also rejects extra fields and boolean/integer substitutions.
    require(rc.canonical(row) == rc.canonical(expected), 'CATALOG_APPROVAL_CHANGED')
    return expected


def validate_gate(gate, target, tables, *, closing=False):
    require(isinstance(gate, dict) and set(gate) == GATE_FIELDS, 'INVALID_GATE_RECORD')
    require(type(gate['schema_version']) is int and gate['schema_version'] == 1 and gate['record_type'] == 'GATE'
            and gate['pk'] == keys(target)['gate'] and gate['scope'] == scope(target)
            and rc.integer(gate['revision']) and rc.is_digest(gate['initialization_id'])
            and gate['state'] in {'OPEN', 'CLOSED'} and rc.text(gate['updated_at']), 'INVALID_GATE_RECORD')
    require(set(gate['tables']) == {'gate', 'ledger'}, 'INVALID_GATE_RECORD')
    for value in gate['tables'].values():
        identity(value)
    require(gate['tables']['gate'] == tables['gate'], 'GATE_INCARNATION_CHANGED')
    # Closing is restrictive and must not depend on the ledger being available.
    if not closing:
        require(gate['tables']['ledger'] == tables['ledger'], 'LEDGER_INCARNATION_CHANGED')
    require(gate['execution_ledger_arn'] == gate['tables']['ledger']['table_arn'], 'LEDGER_BINDING_CHANGED')
    last = gate['last_decision']
    require(isinstance(last, dict) and set(last) == {'decision_id', 'reference'} and rc.is_digest(last['decision_id']), 'INVALID_GATE_RECORD')
    reference(last['reference'])
    binding = gate['approval_binding']
    if binding is None:
        require(gate['state'] == 'CLOSED' and gate['admission_generation'] is None and gate['catalog_sha256'] is None, 'UNBOUND_GATE_OPEN')
    else:
        approval_record(binding)
        require(gate['admission_generation'] == binding['admission_generation'] and gate['catalog_sha256'] == binding['catalog_sha256'], 'CATALOG_BINDING_CHANGED')
    closure = gate['closure']
    if gate['state'] == 'OPEN':
        require(closure is None, 'INVALID_CLOSURE')
    else:
        require(isinstance(closure, dict) and set(closure) == {'id', 'phase'}
                and rc.is_digest(closure['id']) and closure['phase'] in {'CLOSED', 'FENCED', 'DRAINED'}, 'INVALID_CLOSURE')


def validate_accounting(accounting, gate, target):
    require(isinstance(accounting, dict) and set(accounting) == ACCOUNTING_FIELDS, 'MISSING_OR_INVALID_ACCOUNTING')
    require(type(accounting['schema_version']) is int and accounting['schema_version'] == 1 and accounting['record_type'] == 'ACCOUNTING'
            and accounting['pk'] == keys(target)['accounting'] and accounting['scope'] == scope(target)
            and accounting['initialization_id'] == gate['initialization_id']
            and rc.integer(accounting['unresolved_launches']) and rc.integer(accounting['occupied_slots'])
            and accounting['occupied_slots'] >= accounting['unresolved_launches'], 'MISSING_OR_INVALID_ACCOUNTING')


@dataclass(frozen=True)
class TrustedContext:
    # Construct only after protected selection, approval and evidence retention.
    target: dict
    tables: dict
    permitted_commands: frozenset
    expected_gate_sha256: str | None = None
    decision_id: str | None = None
    evidence_reference: dict | None = None
    first_use_verified: bool = False
    approval_binding: dict | None = None


def typed(value):
    from boto3.dynamodb.types import TypeSerializer
    return TypeSerializer().serialize(value)


def condition(previous):
    names, values, clauses = {}, {}, []
    for i, (key, value) in enumerate(sorted(previous.items())):
        names[f'#f{i}'], values[f':v{i}'] = key, typed(value)
        clauses.append(f'#f{i} = :v{i}')
    return {'ConditionExpression': ' AND '.join(clauses), 'ExpressionAttributeNames': names, 'ExpressionAttributeValues': values}


def check(table, record):
    return {'ConditionCheck': {'TableName': table, 'Key': {'pk': typed(record['pk'])}, **condition(record)}}


def create(table, record):
    return {'Put': {'TableName': table, 'Item': {k: typed(v) for k, v in record.items()},
                    'ConditionExpression': 'attribute_not_exists(#pk)', 'ExpressionAttributeNames': {'#pk': 'pk'}}}


def change_gate(table, before, after):
    request = {'TableName': table, 'Key': {'pk': typed(before['pk'])}, **condition(before)}
    assignments = []
    for i, (key, value) in enumerate(sorted(after.items())):
        if key == 'pk':
            continue
        request['ExpressionAttributeNames'][f'#n{i}'] = key
        request['ExpressionAttributeValues'][f':n{i}'] = typed(value)
        assignments.append(f'#n{i} = :n{i}')
    request['UpdateExpression'] = 'SET ' + ', '.join(assignments)
    return {'Update': request}


def accounting_check(table, accounting, *, drained):
    # Counters are checked live, not frozen at inspection: completions may proceed.
    metadata = {k: v for k, v in accounting.items() if k not in {'unresolved_launches', 'occupied_slots'}}
    result = check(table, metadata)
    request = result['ConditionCheck']
    request['ExpressionAttributeNames'].update({'#pending': 'unresolved_launches', '#occupied': 'occupied_slots'})
    request['ExpressionAttributeValues'][':zero'] = typed(0)
    request['ConditionExpression'] += ' AND #pending = :zero AND #occupied ' + ('= :zero' if drained else '>= :zero')
    return result


class DynamoStore:
    """Multi-table control transactions, using existing item permissions."""
    def __init__(self, client, target, tables):
        require(client.meta.config.retries.get('total_max_attempts') == 1, 'DYNAMODB_RETRIES_MUST_BE_DISABLED')
        require(client.meta.region_name == target['region'], 'CLIENT_REGION_MISMATCH')
        self.client, self.target, self.tables = client, target, tables

    def read(self, command, deployment_id=None):
        from boto3.dynamodb.types import TypeDeserializer
        deserialize = TypeDeserializer().deserialize
        pairs = [('gate', self.tables['gate']['table_arn'], keys(self.target)['gate'])]
        if command != 'close':
            pairs.append(('accounting', self.tables['ledger']['table_arn'], keys(self.target)['accounting']))
        if command == 'open':
            pairs.extend([('catalog', self.tables['gate']['table_arn'], CATALOG_KEY),
                          ('environment', self.target['coordination']['table_arn'], 'ENVIRONMENT'),
                          ('operation', self.target['coordination']['table_arn'], 'OPERATION#' + deployment_id)])
        try:
            response = self.client.transact_get_items(TransactItems=[{'Get': {'TableName': table, 'Key': {'pk': typed(key)}}} for _, table, key in pairs])
            require(len(response['Responses']) == len(pairs), 'INVALID_SNAPSHOT')
            return {name: rc._plain({k: deserialize(v) for k, v in item['Item'].items()}) if item.get('Item') else None
                    for (name, _, _), item in zip(pairs, response['Responses'], strict=True)}
        except Exception as error:
            raise rc.StoreReadError('CONTROL_SNAPSHOT_UNAVAILABLE') from error

    def commit(self, transactions):
        import uuid
        try:
            response = self.client.transact_write_items(TransactItems=transactions, ClientRequestToken=str(uuid.uuid4()))
        except Exception as error:
            response = getattr(error, 'response', None) or {}
            code = response.get('Error', {}).get('Code')
            if response.get('ResponseMetadata', {}).get('RetryAttempts', 0) == 0 and code in {
                'TransactionCanceledException', 'ConditionalCheckFailedException', 'AccessDeniedException', 'ValidationException', 'ResourceNotFoundException'
            }:
                raise rc.StoreRejected(code) from error
            raise rc.StoreUncertain('WRITE_ACKNOWLEDGEMENT_UNKNOWN') from error
        metadata = response.get('ResponseMetadata', {})
        if metadata.get('HTTPStatusCode') != 200 or metadata.get('RetryAttempts', 0) != 0:
            raise rc.StoreUncertain('WRITE_ACKNOWLEDGEMENT_UNKNOWN')


class Controller:
    def __init__(self, store, context, publication_reader, *, clock=None):
        self.store, self.context, self.publication_reader = store, deepcopy(context), publication_reader
        self.clock = clock or (lambda: datetime.now(timezone.utc).isoformat())

    def opening(self, snapshot):
        context, target = self.context, self.context.target
        binding = context.approval_binding
        approval_record(binding)
        require('broker_artifact' in target and rc.digest(target) == binding['application_target_sha256']
                and rc.digest(target['broker_artifact']) == binding['promotion_sha256'], 'APPROVED_TARGET_CHANGED')
        require(isinstance(snapshot.get('catalog'), dict), 'INDEPENDENT_CATALOG_APPROVAL_REQUIRED')
        verifier = rc.Coordinator(rc.MemoryStore(), rc.TrustedContext(
            rm.scope(target), target['coordination']['parameter_name'], frozenset()), self.publication_reader)
        expected = expected_approval(target, snapshot, verifier, binding['deployment_operation_id'],
                                     binding['qualification_reference'])
        require(rc.canonical(binding) == rc.canonical(expected), 'APPROVED_CATALOG_CHANGED')
        environment, operation = snapshot['environment'], snapshot['operation']
        require(verifier._current_publication() == environment['publication'], 'FOUNDATION_NOT_ELIGIBLE')
        catalog = verify_catalog(snapshot, binding)
        return [check(target['coordination']['table_arn'], environment),
                check(target['coordination']['table_arn'], operation),
                check(context.tables['gate']['table_arn'], catalog)]

    def execute(self, command):
        context, target = self.context, self.context.target
        result = {'schema_version': 1, 'command': command, 'scope': scope(target), 'execution_allowed': False,
                  'decision_id': context.decision_id, 'status': 'ERROR', 'reason': 'CONTROL_SNAPSHOT_UNAVAILABLE'}
        try:
            require(command in COMMANDS and command in context.permitted_commands, 'COMMAND_NOT_AUTHORIZED')
            identifier = context.approval_binding['deployment_operation_id'] if command == 'open' else None
            snapshot = self.store.read(command, identifier)
            gate, accounting = snapshot['gate'], snapshot.get('accounting')
            result.update(expected_gate_sha256=rc.digest(gate), tables=context.tables)
            if gate is not None:
                validate_gate(gate, target, context.tables, closing=command == 'close')
                result.update(state=gate['state'], revision=gate['revision'], closure=gate['closure'])
                if gate['state'] == 'CLOSED':
                    result['next_admission_generation'] = next_generation(gate)
            if command == 'status':
                if gate is None:
                    require(accounting is None, 'ORPHAN_ACCOUNTING_HISTORY')
                    result.update(status='OBSERVED', reason='UNINITIALIZED', state='ABSENT')
                else:
                    validate_accounting(accounting, gate, target)
                    result.update(status='OBSERVED', reason='CONTROL_SNAPSHOT', accounting={k: accounting[k] for k in ('unresolved_launches', 'occupied_slots')})
                return result
            require(rc.is_digest(context.decision_id) and context.expected_gate_sha256 == rc.digest(gate), 'STALE_GATE_DECISION')
            reference(context.evidence_reference)
            last = {'decision_id': context.decision_id, 'reference': context.evidence_reference}
            if command == 'initialize-closed':
                require(gate is None and accounting is None and context.first_use_verified, 'FIRST_USE_NOT_ESTABLISHED')
                for table in context.tables.values():
                    identity(table)
                after = {'pk': keys(target)['gate'], 'schema_version': 1, 'record_type': 'GATE', 'scope': scope(target),
                         'state': 'CLOSED', 'admission_generation': None, 'catalog_sha256': None,
                         'execution_ledger_arn': context.tables['ledger']['table_arn'], 'tables': context.tables,
                         'initialization_id': context.decision_id, 'revision': 0, 'approval_binding': None,
                         'closure': {'id': context.decision_id, 'phase': 'CLOSED'}, 'last_decision': last, 'updated_at': self.clock()}
                counters = {'pk': keys(target)['accounting'], 'schema_version': 1, 'record_type': 'ACCOUNTING', 'scope': scope(target),
                            'initialization_id': context.decision_id, 'unresolved_launches': 0, 'occupied_slots': 0}
                actions = [create(context.tables['gate']['table_arn'], after), create(context.tables['ledger']['table_arn'], counters)]
            else:
                require(gate is not None, 'GATE_NOT_INITIALIZED')
                after = deepcopy(gate)
                after.update(revision=gate['revision'] + 1, last_decision=last, updated_at=self.clock())
                checks = []
                if command == 'close':
                    if gate['state'] == 'CLOSED':
                        result.update(status='OBSERVED', reason='ALREADY_CLOSED')
                        return result
                    after.update(state='CLOSED', closure={'id': context.decision_id, 'phase': 'CLOSED'})
                else:
                    validate_accounting(accounting, gate, target)
                    require(gate['state'] == 'CLOSED', 'GATE_NOT_CLOSED')
                    require(accounting['unresolved_launches'] == 0, 'UNRESOLVED_LAUNCHES')
                    drained = command in {'mark-drained', 'open'}
                    if drained:
                        require(accounting['occupied_slots'] == 0, 'OCCUPIED_JOB_SLOTS')
                    phase = gate['closure']['phase']
                    if command == 'mark-fenced':
                        if phase in {'FENCED', 'DRAINED'}:
                            result.update(status='OBSERVED', reason='ALREADY_FENCED')
                            return result
                        after['closure']['phase'] = 'FENCED'
                    elif command == 'mark-drained':
                        require(phase in {'FENCED', 'DRAINED'}, 'LAUNCH_FENCE_INCOMPLETE')
                        if phase == 'DRAINED':
                            result.update(status='OBSERVED', reason='ALREADY_DRAINED')
                            return result
                        after['closure']['phase'] = 'DRAINED'
                    elif command == 'open':
                        require(phase == 'DRAINED', 'JOB_DRAIN_INCOMPLETE')
                        checks = self.opening(snapshot)
                        after.update(state='OPEN', closure=None, approval_binding=context.approval_binding,
                                     admission_generation=context.approval_binding['admission_generation'], catalog_sha256=context.approval_binding['catalog_sha256'])
                    checks.insert(0, accounting_check(context.tables['ledger']['table_arn'], accounting, drained=drained))
                actions = [change_gate(context.tables['gate']['table_arn'], gate, after), *checks]
            self.store.commit(actions)
            result.update(status='COMMITTED', reason='CONDITIONAL_TRANSITION_ACKNOWLEDGED', state=after['state'], revision=after['revision'], closure=after['closure'])
        except rc.StoreUncertain:
            result.update(status='UNCERTAIN', reason='WRITE_ACKNOWLEDGEMENT_UNKNOWN')
        except rc.StoreRejected:
            result.update(status='REJECTED', reason='CONDITIONAL_WRITE_REJECTED')
        except rc.StoreReadError:
            pass
        except rc.PublicationError:
            result.update(status='ERROR', reason='FOUNDATION_PUBLICATION_UNAVAILABLE')
        except Rejected as error:
            result.update(status='REJECTED', reason=str(error))
        except (ValueError, KeyError, TypeError, AttributeError):
            result.update(status='ERROR', reason='INVALID_CONTROL_INPUT_OR_RECORD')
        return result

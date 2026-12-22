"""Protected side of one launcher IAM Query exchange. No listener or workflow.

Only the request body comes from the provider. A protected host must authenticate
the approval, executor, rendered saved plan, reviewed snapshot and live observers
independently. Do not run Terraform, providers or application code in this process.
"""

import re
import time
from urllib.parse import parse_qsl

import application_release_plan as plan
import broker_artifact
import job_admission
import job_release
import release_coordinator as rc
import release_manifest as rm


def verify_query(body, change):
    """Decode once, reject duplicate fields and check every argument. Never forward the body."""
    rm.require(type(body) is bytes and 0 < len(body) <= 64 * 1024
               and not re.search(rb'%(?![0-9a-fA-F]{2})', body), 'INVALID_LAUNCHER_QUERY')
    try:
        pairs = parse_qsl(body.decode('ascii'), keep_blank_values=True, strict_parsing=True,
                          errors='strict', max_num_fields=5)
    except ValueError:
        raise rm.ManifestError('INVALID_LAUNCHER_QUERY') from None
    fields = dict(pairs)
    rm.require(len(fields) == len(pairs) == 5 and fields.pop('Version', None) == '2010-05-08',
               'INVALID_LAUNCHER_QUERY')
    change.verify_request(fields.pop('Action', None), fields)


def verify_plan(*, prepared, manifest, approval, executor, bundle, downloaded_object,
                plan_json, decision, package_reader):
    """Reconstruct the reviewed effect without claiming or granting execution."""
    verified = rm.verify_launcher_release(manifest, prepared=prepared, approval=approval, executor=executor,
                                          bundle=bundle, downloaded_object=downloaded_object)
    binding = verified['binding']
    target = prepared['resolved']['configuration']
    rm.require(len(binding['jobs']) == 1 and binding['jobs'][0]['mode'] == 'DRAINED'
               and binding['jobs'][0]['target_id'] == binding['target_id']
               and binding['jobs'][0]['scope']['application_id'] == target['application_id']
               and rc.digest(target) == prepared['resolved']['sha256'], 'PROMOTION_TARGET_CHANGED')
    # The authenticated decision binds the binary plan (through the manifest)
    # and the independently rendered JSON. Neither supplied digest is authority.
    rm.require(rm.sha256(decision) == approval.reference['sha256'], 'PROMOTION_REVIEW_CHANGED')
    review = rm.json_bytes(decision)
    rm.fields(review, 'schema_version executor promotion manifest_sha256 plan_json_sha256 registration_sha256 controls expires_at',
              'INVALID_PROMOTION_REVIEW')
    rm.require(rc.integer(review['schema_version']) and review['schema_version'] == 1
               and rc.canonical(review['executor']) == rc.canonical(binding['executor'])
               and review['manifest_sha256'] == verified['manifest_sha256']
               and review['plan_json_sha256'] == rm.sha256(plan_json) and rc.integer(review['expires_at'], 1)
               and (review['registration_sha256'] is None or rc.is_digest(review['registration_sha256'])),
               'PROMOTION_REVIEW_CHANGED')
    # The caller's release workflow and the reusable privileged job have
    # separate identities. The host authenticates the latter independently.
    promotion = review['promotion']
    rm.fields(promotion, 'environment workflow_ref', 'INVALID_PROMOTION_IDENTITY')
    repo = re.escape(binding['executor']['repository'])
    rm.require(re.fullmatch(repo + r'/\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml@[0-9a-f]{40}', promotion['workflow_ref'])
               and re.fullmatch(r'[A-Za-z0-9_.:-]+', promotion['environment'])
               and promotion['environment'].casefold() not in {
                   target['execution'][key].casefold() for key in ('plan_environment', 'apply_environment')
               }, 'INVALID_PROMOTION_IDENTITY')
    controls = review['controls']
    rm.fields(controls, 'state_version_id state_lineage state_serial state_sha256 fence_id catalog_sha256',
              'INVALID_PROMOTION_CONTROLS')
    proof = binding['jobs'][0]
    generation = job_admission.generation(proof['scope'], proof['initialization_id'], proof['closure_id'])
    _, catalog = job_admission.catalog_for_generation(target, generation, binding)
    rm.require(all(rc.text(controls[k]) for k in ('state_version_id', 'state_lineage', 'fence_id'))
               and controls['state_version_id'] != 'null' and rc.integer(controls['state_serial'])
               and rc.is_digest(controls['state_sha256']) and controls['catalog_sha256'] == catalog
               and prepared['inputs']['admission_generation'] == generation,
               'INVALID_PROMOTION_CONTROLS')
    document = rm.json_bytes(plan_json)
    rm.require(document.get('applyable') is True and document.get('complete') is True
               and document.get('errored') is False and not document.get('deferred_changes')
               and not document.get('action_invocations')
               and document['terraform_version'] == prepared['toolchain']['terraform_version'],
               'INCOMPLETE_PROMOTION_PLAN')
    job_release.plan_inventory(document, prepared, foundation=False)
    package = broker_artifact.fetch_promoted(target, package_reader)
    change = broker_artifact.check_deployment(
        document['planned_values'], prepared, package, output_changes=document['output_changes'],
        resource_changes=document['resource_changes'], resource_drift=document.get('resource_drift', []))
    rm.require(change is not None, 'LAUNCHER_UPDATE_REQUIRED')
    return binding, change, review


def _roles(target):
    partition = target['coordination']['table_arn'].split(':')[1]
    prefix = f"{target['cloud_name']}-{target['environment']}-{target['application_id']}"
    writer = f"arn:{partition}:iam::{target['account_id']}:role/application-deployment/{prefix}-promotion"
    reader = target['execution']['plan_role_arn']
    roles = (reader, writer, target['execution']['apply_role_arn'], target['coordination']['coordinator_role_arn'],
             target['artifacts']['upload_role_arn'], target['artifacts']['download_role_arn'])
    # STS assumed-role ARNs omit the IAM role path.
    rm.require(len({role.rsplit('/', 1)[-1].casefold() for role in roles}) == len(roles),
               'SHARED_PROMOTION_AUTHORITY')
    return reader, writer


def _check_controls(observe, binding, review, target_sha256):
    # The live lock belongs to this operation. Its ID is available only once
    # the backend is locked, so pin it across the exchange, after plan review.
    current = observe()
    rm.fields(current, 'controls operation_id binding_sha256 lock_id exclusive target_sha256 promotion',
              'INVALID_PROMOTION_OBSERVATION')
    rm.require(current['exclusive'] is True and current['operation_id'] == rc.operation_id(binding)
               and current['binding_sha256'] == rc.digest(binding) and current['promotion'] == review['promotion']
               and current['target_sha256'] == target_sha256 and rc.text(current['lock_id'])
               and rc.canonical(current['controls']) == rc.canonical(review['controls']), 'PROMOTION_CONTROLS_CHANGED')
    return current['lock_id']


def _check_claim(controller, binding, claim):
    environment, operation = controller._snapshot(claim['operation_id'])
    rm.require(environment['revision'] == claim['environment_revision']
               and environment['active_operation_id'] == claim['operation_id']
               and operation['state'] == 'EXECUTION_CLAIMED' and operation['binding'] == binding
               and operation['execution_claim_id'] == claim['execution_claim_id']
               and controller._application_eligible(environment, binding), 'PROMOTION_CLAIM_CHANGED')


def mediate(body, *, artifacts, snapshot, store, publication_reader, job_reader, observe,
            reader_credentials, get_promotion_credentials, clock=time.time):
    """Consume a fresh claim in this invocation. Never accept a serialized grant.

    The protected host supplies all keyword arguments. A write receipt never
    records an outcome, accepts the release or grants another attempt.
    """
    result = {'schema_version': 1, 'execution_allowed': False, 'status': 'REJECTED', 'reason': 'REVIEW_FAILED'}
    try:
        binding, change, review = verify_plan(**artifacts)
        result['reason'] = 'REQUEST_REJECTED'
        verify_query(body, change)
        result['reason'] = 'PRECONDITION_FAILED'
        resolved = artifacts['prepared']['resolved']
        target = resolved['configuration']
        reader_role, writer_role = _roles(target)
        prior = snapshot['operation']
        if review['registration_sha256'] is None:
            rm.require(prior['state'] == 'RESERVED' and prior['binding'] == binding, 'RESERVATION_REQUIRED')
            command = 'claim-execution'
        else:
            rm.require(rc.digest(prior) == review['registration_sha256'], 'REGISTRATION_CHANGED')
            command = 'claim-stage'
        context = rc.TrustedContext(binding['scope'], target['coordination']['parameter_name'],
                                    frozenset({command}), binding, expected_snapshot_sha256=rc.digest(snapshot))
        controller = rc.Coordinator(store, context, publication_reader, job_reader=job_reader)
        lock = _check_controls(observe, binding, review, resolved['sha256'])
        rm.require(clock() < review['expires_at'], 'PROMOTION_EXPIRED')
        reader = plan.aws_session(reader_credentials, target['region'], reader_role)('iam')
        change.verify_iam(reader, after=False)
        # The coordinator atomically checks ownership, the drained gate and
        # accounting. A lost acknowledgement cannot be exchanged for a write.
        result.update(operation_id=rc.operation_id(binding), status='RECOVERY_REQUIRED', reason='CLAIM_UNKNOWN')
        claim = controller.execute(command, binding=binding, execution_claim_id=prior['execution_claim_id'])
        if claim['status'] == 'UNCERTAIN':
            return result
        if claim['status'] != 'EXECUTION_GRANTED' or claim['execution_allowed'] is not True:
            return dict(result, status='REJECTED', reason='FRESH_CLAIM_REQUIRED')
        result.update(reason='CLAIM_RECHECK_FAILED', execution_claim_id=claim['execution_claim_id'],
                      binding_sha256=claim['binding_sha256'])

        def recheck_claim():
            rm.require(_check_controls(observe, binding, review, resolved['sha256']) == lock,
                       'PROMOTION_LOCK_CHANGED')
            # The outcome reporter can interrupt this claim during any external
            # read. Read the owner last, then check the approval's deadline.
            _check_claim(controller, binding, claim)
            rm.require(clock() < review['expires_at'], 'PROMOTION_EXPIRED')

        recheck_claim()
        result['reason'] = 'WRITER_UNAVAILABLE'
        promotion_credentials = get_promotion_credentials()
        rm.require(reader_credentials['AWS_ACCESS_KEY_ID'] != promotion_credentials['AWS_ACCESS_KEY_ID'],
                   'SHARED_PROMOTION_CREDENTIALS')
        writer = plan.aws_session(promotion_credentials, target['region'], writer_role)('iam')
        rm.require(writer is not reader and writer.meta.config.retries.get('total_max_attempts') == 1,
                   'UNSAFE_PROMOTION_CLIENT')

        def verify_current(after):
            change.verify_iam(reader, after=after)
            rm.require(controller._current_publication() == binding['foundation']['publication']
                       and len(controller.job_reader(binding['jobs'])) == 2, 'PROMOTION_INPUTS_CHANGED')
            recheck_claim()

        result['reason'] = 'PRE_WRITE_CHECK_FAILED'
        verify_current(False)
        # Rebuild from the immutable reviewed plan. Never sign caller bytes,
        # forward headers or expose the signer to a provider or backend.
        result['reason'] = 'WRITE_UNCONFIRMED'
        response = writer.put_role_policy(RoleName=change.role_name, PolicyName=change.policy_name,
                                          PolicyDocument=change.after)
        metadata = response['ResponseMetadata']
        rm.require(metadata['HTTPStatusCode'] == 200 and rc.integer(metadata['RetryAttempts'])
                   and metadata['RetryAttempts'] == 0 and rc.text(metadata['RequestId']),
                   'PROMOTION_ACKNOWLEDGEMENT_UNKNOWN')
        result['reason'] = 'READBACK_UNCONFIRMED'
        verify_current(True)
        result.update(status='WRITE_VERIFIED', reason='INDEPENDENT_READBACK_MATCHED', request_id=metadata['RequestId'])
    except Exception:
        # Includes SDK errors and ambiguous writes. Do not relay credentials,
        # caller data, policy contents, service errors or a reusable grant.
        return result
    return result

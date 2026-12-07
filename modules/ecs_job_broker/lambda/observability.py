"""Best-effort broker observations; metrics never establish execution authority."""

import json
import re


SIGNALS = ("LaunchRejected", "RecoveryAttention", "TaskFailure", "BrokerFault")
_FIXED_REASONS = frozenset({
    "INVALID_BATCH", "INVALID_DELIVERY_CONTEXT", "INVALID_RUNTIME_CONTEXT",
    "DELIVERY_AUTHENTICATION_FAILED", "BOOTSTRAP_FAILED", "BUDGET_EXHAUSTED",
    "PROCESSING_ERROR", "INVALID_CATALOG", "CATALOG_SCOPE_MISMATCH",
    "REQUEST_REJECTED", "PRODUCER_NOT_AUTHORIZED", "COMPLETION_INVALID_JSON",
    "DUPLICATE_UNRESOLVED", "DUPLICATE_INVALID_RECORD", "DUPLICATE_RESOLVED",
})
_ADMISSION_REASONS = frozenset({
    "ACKNOWLEDGED", "REQUEST_EXISTS", "INTENT_CONFLICT", "GATE_NOT_ELIGIBLE",
    "SLOT_UNAVAILABLE", "ACCOUNTING_CONDITION_FAILED", "PERMISSION_DENIED",
    "CONFIGURATION_ERROR", "TRANSIENT_SERVICE_FAILURE", "TRANSACTION_CANCELED",
    "TRANSACTION_IN_PROGRESS", "TOKEN_MISMATCH", "UNCLASSIFIED_FAILURE",
    "UNEXPECTED_RESPONSE", "LOOKUP_FAILED", "ORIGINAL_REQUEST_MISSING",
    "INVALID_REQUEST_RECORD",
})
_COMPLETION_REASONS = frozenset({
    "INVALID_EVENT", "EVENT_SCOPE_MISMATCH", "NOT_TERMINAL", "LOOKUP_READ_FAILED",
    "LOOKUP_NOT_FOUND", "INVALID_LOOKUP", "REQUEST_READ_FAILED", "REQUEST_NOT_FOUND",
    "INVALID_REQUEST", "LAUNCH_NOT_RECORDED", "LAUNCH_IDENTITY_MISMATCH",
    "TERMINAL_ALREADY_RECORDED", "INVALID_TERMINAL_RECORD", "ACKNOWLEDGED",
    "WRITE_REJECTED", "WRITE_UNKNOWN",
})
_REASONS = _FIXED_REASONS | frozenset(
    f"ADMISSION_{outcome}:{reason}"
    for outcome in ("CONFIRMED", "DUPLICATE", "CONFLICT", "REJECTED", "UNKNOWN")
    for reason in _ADMISSION_REASONS
) | frozenset(
    f"COMPLETION_{outcome}:{reason}"
    for outcome in ("RECORDED", "ALREADY_RECORDED", "IGNORED", "DEFERRED", "REJECTED", "UNKNOWN")
    for reason in _COMPLETION_REASONS
) | frozenset(
    f"LAUNCH_{launch}_RECORDING_{write}"
    for launch in ("ACCEPTED", "REJECTED", "UNKNOWN")
    for write in ("CONFIRMED", "REJECTED", "UNKNOWN", "NOT_ATTEMPTED")
) | frozenset(
    f"DISPATCH_{reason}:{write}"
    for reason in ("ADMISSION_NOT_CONFIRMED", "LAUNCHER_SETUP_FAILED", "INVALID_LAUNCHER_RETRY_POLICY", "CLAIM_NOT_CONFIRMED")
    for write in ("CONFIRMED", "REJECTED", "UNKNOWN", "NOT_ATTEMPTED")
)
_FAULTS = _FIXED_REASONS - {
    "REQUEST_REJECTED", "PRODUCER_NOT_AUTHORIZED", "DUPLICATE_UNRESOLVED", "DUPLICATE_RESOLVED",
}


def _label(value):
    # Bound printable metadata only. This is log hygiene, not API validation.
    return value if isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,255}", value) else None


def terminal_diagnostics(evidence):
    """Reduce already-bound terminal evidence; never decide slot release here."""
    evidence = evidence if isinstance(evidence, dict) else {}
    rows = evidence.get("containers")
    exits = []
    incomplete = not isinstance(rows, list) or not rows
    for row in rows if isinstance(rows, list) else []:
        row = row if isinstance(row, dict) else {}
        name, code = _label(row.get("name")), row.get("exit_code")
        if name is None:
            incomplete = True
            continue
        if type(code) is not int:
            code = None
            incomplete = True
        exits.append({"name": name, "exit_code": code})
    return {
        "startup_failed": evidence.get("stop_code") == "TaskFailedToStart",
        "nonzero_exit": any(row["exit_code"] is not None and row["exit_code"] != 0 for row in exits),
        "exit_information": "UNKNOWN" if incomplete else "OBSERVED",
        "containers": exits,
    }


def diagnostic_event(result, context, *, application_id=None, environment=None, delivery_kind=None):
    """Allowlisted projection: never serialize a result or exception wholesale."""
    reason = result.reason if result.reason in _REASONS else "UNCLASSIFIED_REASON"
    fault = reason in _FAULTS or reason == "UNCLASSIFIED_REASON"
    if reason.startswith("ADMISSION_"):
        fault = reason.split(":", 1)[1] not in {
            "ACKNOWLEDGED", "REQUEST_EXISTS", "INTENT_CONFLICT", "GATE_NOT_ELIGIBLE", "SLOT_UNAVAILABLE",
        }
    elif reason.startswith("COMPLETION_"):
        fault = fault or reason.startswith(("COMPLETION_UNKNOWN:", "COMPLETION_REJECTED:"))
    elif reason.startswith("DISPATCH_"):
        fault = True
    elif reason.startswith("LAUNCH_"):
        fault = result.recording_outcome != "CONFIRMED"
    diagnostics = result.task_diagnostics
    event = {
        "schema_version": 1, "event_type": "JOB_BROKER_RESULT",
        "delivery_kind": delivery_kind if delivery_kind in {"REQUEST", "COMPLETION"} else "UNKNOWN",
        "disposition": result.disposition.value, "reason": reason,
        "LaunchRejected": result.launch_outcome == "REJECTED",
        "RecoveryAttention": result.recovery_attention is True,
        "TaskFailure": bool(diagnostics and (diagnostics["startup_failed"] or diagnostics["nonzero_exit"])),
        "BrokerFault": fault,
    }
    for name, value in {
        "application_id": application_id, "environment": environment,
        "invocation_id": getattr(context, "aws_request_id", None), "job_key": result.job_key,
    }.items():
        if _label(value) is not None:
            event[name] = value
    for name, pattern in {
        "request_pk": r"request:v1:[0-9a-f]{64}",
        "attempt_id": r"[0-9a-f]{32}", "dispatch_id": r"[0-9a-f]{32}",
        "task_arn": r"arn:[a-z0-9-]+:ecs:[a-z0-9-]+:[0-9]{12}:task/[A-Za-z0-9_/-]+",
    }.items():
        value = getattr(result, name)
        if isinstance(value, str) and len(value) <= 512 and re.fullmatch(pattern, value):
            event[name] = value
    if result.launch_outcome in {"NOT_ATTEMPTED", "ACCEPTED", "REJECTED", "UNKNOWN"}:
        event["launch_outcome"] = result.launch_outcome
    if result.recording_outcome in {"NOT_ATTEMPTED", "CONFIRMED", "REJECTED", "UNKNOWN", "OBSERVED"}:
        event["recording_outcome"] = result.recording_outcome
    if diagnostics is not None:
        event["task_diagnostics"] = diagnostics
    return event


def emit_result(result, context, **scope):
    try:
        print(json.dumps(diagnostic_event(result, context, **scope), sort_keys=True, separators=(",", ":")), flush=True)
    except Exception:
        # Diagnostics cannot change acknowledgement, accounting or launch behavior.
        # Abrupt termination/log delivery loss still needs native metrics/recovery.
        pass

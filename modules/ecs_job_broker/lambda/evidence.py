"""Write-only capture of original dispatch evidence; never grants recovery authority."""
from datetime import datetime, timezone
import hashlib
import json

MAX_CAPTURE_BYTES = 1024 * 1024


def canonical(value):
    # Botocore ECS responses contain datetime values. Keep their UTC instant in
    # the retained JSON; do not silently stringify arbitrary Python objects.
    def encode(value):
        if isinstance(value, datetime) and value.tzinfo is not None:
            return value.astimezone(timezone.utc).isoformat()
        raise TypeError("Unsupported evidence value")
    return json.dumps(value, sort_keys=True, separators=(",", ":"), default=encode, allow_nan=False).encode()


def validate_config(value, application_id, account_id, region):
    if not isinstance(value, dict) or set(value) != {"bucket", "kms_key_id", "prefix"}:
        raise ValueError("Invalid evidence capture configuration")
    key = value["kms_key_id"].split(":")
    if (not isinstance(value["bucket"], str) or not value["bucket"]
            or any(c in value["bucket"] for c in "/*?$:")
            or value["prefix"] != f"job-recovery-evidence/{application_id}/captures/"
            or len(key) != 6 or key[0] != "arn" or key[2:5] != ["kms", region, account_id]
            or not key[5].startswith("key/") or any(c in value["kms_key_id"] for c in "*?$")):
        raise ValueError("Evidence capture scope changed")


def capture(s3, storage, scope, binding, kind, payload):
    value = {"schema_version": 1, "scope": scope, **binding, "kind": kind, **payload}
    body = canonical(value)
    if len(body) > MAX_CAPTURE_BYTES:
        raise ValueError("Evidence capture exceeds retained source limit")
    digest = hashlib.sha256(body).hexdigest()
    # Content-addressed names keep collisions from replacing a different event.
    # Recovery still binds a VersionId and hash, never a mutable latest object.
    key = f"{storage['prefix']}{binding['attempt_id']}/{binding['dispatch_id']}/{digest}.json"
    response = s3.put_object(Bucket=storage["bucket"], Key=key, Body=body,
                             ContentType="application/json", ServerSideEncryption="aws:kms",
                             SSEKMSKeyId=storage["kms_key_id"], BucketKeyEnabled=True)
    version = response.get("VersionId")
    if not isinstance(version, str) or not version or version == "null":
        raise ValueError("Evidence capture requires versioned storage")
    return {"bucket": storage["bucket"], "key": key, "version_id": version, "sha256": digest}

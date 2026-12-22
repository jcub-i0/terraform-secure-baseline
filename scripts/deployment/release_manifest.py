#!/usr/bin/env python3
"""Offline target/manifest contracts; no AWS clients, approvals or Terraform runner.

Protected integration must authenticate configuration, admitted source, execution,
coordinator status, artifact receipts and VerifiedApproval independently. Python
types and caller-supplied hashes are not authentication. Inputs are bytes so the
same code can check synthetic fixtures without a live storage or execution path.
"""

from copy import deepcopy
from dataclasses import dataclass
import hashlib
from io import BytesIO
from pathlib import Path, PurePosixPath
import stat
from zipfile import BadZipFile, ZipFile

from release_coordinator import canonical, digest, integer, is_digest, read_json, text


INPUT_FILE = "release.tfvars.json"
PLAN_FILE = "application.tfplan"
TEXT_FILE = "application-plan.txt"
METADATA_FILE = "application-plan-metadata.json"
CHECKSUM_FILE = "application-plan.sha256"
LOCK_FILE = ".terraform.lock.hcl"
BUNDLE_FILES = {INPUT_FILE, PLAN_FILE, TEXT_FILE, METADATA_FILE, CHECKSUM_FILE, LOCK_FILE}
# Bound local decompression, not an AWS/Terraform service limit.
MAX_BUNDLE_BYTES = 64 * 1024 * 1024
APPLICATION_INPUTS = {
    "jobs", "schedules", "admission_generation", "on_demand_producer_role_arns",
    "retained_completion_job_keys",
}


class ManifestError(ValueError):
    """Stable reasons only: do not include input values or artifact contents."""


def require(condition, reason):
    if not condition:
        raise ManifestError(reason)


def fields(value, names, reason):
    require(isinstance(value, dict) and set(value) == set(names.split()), reason)


def json_bytes(value):
    require(isinstance(value, bytes), "JSON_BYTES_REQUIRED")
    try:
        return read_json(value.decode("utf-8"))
    except (ValueError, UnicodeError, RecursionError):
        raise ManifestError("INVALID_JSON") from None


def sha256(value):
    require(isinstance(value, bytes), "ARTIFACT_BYTES_REQUIRED")
    return hashlib.sha256(value).hexdigest()


def relative_path(value):
    if value == ".":
        return PurePosixPath(".")
    require(text(value) and "\\" not in value and "\x00" not in value
            and not value.startswith("/") and all(p not in {"", ".", ".."} for p in value.split("/")),
            "UNSAFE_CHECKOUT_PATH")
    return PurePosixPath(value)


def checkout_root(checkout, root):
    """Use before running Terraform; reject symlink roots as well as traversal."""
    parts = relative_path(root).parts
    base = Path(checkout).resolve(strict=True)
    selected = base
    for part in parts:
        selected = selected / part
        require(not selected.is_symlink(), "UNSAFE_CHECKOUT_PATH")
    selected = selected.resolve(strict=True)
    require(selected.is_relative_to(base) and selected.is_dir(), "UNSAFE_CHECKOUT_PATH")
    return selected


def scope(target):
    return {"table_arn": target["coordination"]["table_arn"], "account_id": target["account_id"],
            "region": target["region"], "environment": target["environment"]}


def _target(target):
    broker_fields = {"broker_artifact", "approved_launcher_task_definition_arns"} if "broker_artifact" in target else set()
    fields({k:v for k,v in target.items() if k not in broker_fields}, "application_id cloud_name environment account_id region source backend execution "
           "coordination artifacts runtime_permissions_boundary_arns terraform_version allowed_modes", "INVALID_TARGET")
    if "broker_artifact" in target:
        from broker_artifact import validate_promotion
        validate_promotion(target)
    require(all(text(target[k]) for k in ("application_id", "cloud_name", "environment", "account_id",
                                        "region", "terraform_version")), "INVALID_TARGET")
    modes = target["allowed_modes"]
    require(isinstance(modes, list) and modes and all(m in {"apply", "destroy"} for m in modes)
            and len(set(modes)) == len(modes), "INVALID_ALLOWED_MODES")
    source = target["source"]
    fields(source, "repository root allowed_refs", "INVALID_SOURCE_POLICY")
    relative_path(source["root"])
    require(text(source["repository"]) and isinstance(source["allowed_refs"], list)
            and source["allowed_refs"] and all(text(ref) and ref.startswith("refs/")
            and not any(c in ref for c in "*?") for ref in source["allowed_refs"]), "INVALID_SOURCE_POLICY")
    backend = target["backend"]
    fields(backend, "bucket key region kms_key_id encrypt use_lockfile allowed_account_ids workspace", "INVALID_BACKEND")
    require(text(backend["bucket"]) and backend["key"] == "application.tfstate"
            and backend["region"] == target["region"] and backend["encrypt"] is True
            and backend["use_lockfile"] is True and backend["workspace"] == "default"
            and backend["allowed_account_ids"] == [target["account_id"]], "INVALID_BACKEND")
    execution = target["execution"]
    fields(execution, "repository workflow_ref plan_job apply_job plan_environment apply_environment "
           "plan_role_arn apply_role_arn", "INVALID_EXECUTION_POLICY")
    require(all(text(v) for v in execution.values())
            and execution["workflow_ref"].startswith(execution["repository"] + "/.github/workflows/")
            and "@refs/" in execution["workflow_ref"]
            and execution["plan_job"] != execution["apply_job"]
            and execution["plan_environment"].lower() != execution["apply_environment"].lower(),
            "INVALID_EXECUTION_POLICY")
    coordination = target["coordination"]
    fields(coordination, "table_arn coordinator_role_arn parameter_name parameter_arn", "INVALID_COORDINATION")
    require(text(coordination["table_arn"]) and not any(c in coordination["table_arn"] for c in "*?"), "INVALID_COORDINATION")
    arn = coordination["table_arn"].split(":", 5)
    require(len(arn) == 6 and arn[0] == "arn" and arn[2] == "dynamodb"
            and arn[3:5] == [target["region"], target["account_id"]]
            and arn[5].startswith("table/"), "INVALID_COORDINATION")
    prefix = f"arn:{arn[1]}:"
    name = coordination["parameter_name"]
    require(text(name) and name.startswith("/") and not any(c in name for c in "*?:$")
            and coordination["parameter_arn"] == f"{prefix}ssm:{target['region']}:{target['account_id']}:parameter{name}",
            "INVALID_COORDINATION")
    artifacts = target["artifacts"]
    fields(artifacts, "bucket key_prefix kms_key_id upload_role_arn download_role_arn", "INVALID_ARTIFACT_POLICY")
    require(text(artifacts["bucket"]) and artifacts["bucket"] != backend["bucket"]
            and artifacts["key_prefix"] == f"plans/{target['application_id']}/", "INVALID_ARTIFACT_POLICY")
    roles = [execution["plan_role_arn"], execution["apply_role_arn"], coordination["coordinator_role_arn"],
             artifacts["upload_role_arn"], artifacts["download_role_arn"]]
    require(len(set(roles)) == len(roles), "SHARED_AUTHORITY_ROLE")
    boundaries = target["runtime_permissions_boundary_arns"]
    require(isinstance(boundaries, dict) and boundaries and all(text(k) for k in boundaries), "INVALID_BOUNDARIES")
    for value, resource_prefix in (
        *[(v, f"{prefix}iam::{target['account_id']}:role/") for v in roles],
        *[(v, f"{prefix}iam::{target['account_id']}:policy/") for v in boundaries.values()],
        *[(v, f"{prefix}kms:{target['region']}:{target['account_id']}:key/")
          for v in (backend["kms_key_id"], artifacts["kms_key_id"])],
    ):
        require(text(value) and value.startswith(resource_prefix) and len(value) > len(resource_prefix)
                and not any(c in value for c in "*?"), "AUTHORITY_SCOPE_MISMATCH")


def resolve_target(registry_bytes, *, origin, target_id, mode):
    """origin and registry must be obtained through protected configuration policy."""
    registry = json_bytes(registry_bytes)
    fields(registry, "schema_version targets", "INVALID_REGISTRY")
    require(type(registry["schema_version"]) is int and registry["schema_version"] == 1
            and isinstance(registry["targets"], dict), "INVALID_REGISTRY")
    fields(origin, "repository revision", "INVALID_CONFIGURATION_ORIGIN")
    require(text(origin["repository"]) and is_digest(origin["revision"], 40), "INVALID_CONFIGURATION_ORIGIN")
    require(text(target_id) and target_id in registry["targets"], "UNKNOWN_TARGET")
    target = deepcopy(registry["targets"][target_id])
    _target(target)
    require(mode in target["allowed_modes"], "MODE_NOT_ALLOWED")
    return {"id": target_id, "origin": deepcopy(origin), "sha256": digest(target),
            "configuration": target, "mode": mode}


def _foundation(target, status):
    require(type(status.get("schema_version")) is int and status["schema_version"] == 1 and status.get("command") == "status"
            and status.get("status") == "OBSERVED" and status.get("execution_allowed") is False
            and status.get("scope") == scope(target) and status.get("eligibility") == "ELIGIBLE"
            and integer(status.get("eligibility_epoch"), 1), "FOUNDATION_NOT_ELIGIBLE")
    publication = status.get("publication")
    fields(publication, "name arn version foundation_revision raw_value_sha256 terraform_value_sha256", "INVALID_PUBLICATION")
    require(publication["name"] == target["coordination"]["parameter_name"]
            and publication["arn"] == target["coordination"]["parameter_arn"]
            and integer(publication["version"], 1) and is_digest(publication["foundation_revision"], 40)
            and is_digest(publication["raw_value_sha256"]) and is_digest(publication["terraform_value_sha256"]),
            "INVALID_PUBLICATION")
    return {"eligibility_epoch": status["eligibility_epoch"], "publication": deepcopy(publication)}


def prepare_plan(resolved, *, source, execution, coordinator_status, application_inputs, lockfile, terraform_version):
    """Materialize expected inputs/context. Source admission and identity are upstream.

    The runner must actually use these inputs/backend, suppress ambient overrides,
    and keep providers/modules under reviewed source policy. Hashes cannot prove
    that an arbitrary binary plan was produced by a trustworthy executor.
    """
    target = resolved["configuration"]
    _target(target)
    require(digest(target) == resolved["sha256"] and resolved["mode"] in target["allowed_modes"], "TARGET_CHANGED")
    fields(source, "repository root ref revision", "INVALID_SOURCE")
    require(source["repository"] == target["source"]["repository"] and source["root"] == target["source"]["root"]
            and source["ref"] in target["source"]["allowed_refs"] and is_digest(source["revision"], 40), "SOURCE_NOT_ADMITTED")
    fields(execution, "repository workflow_ref workflow_sha commit_sha run_id run_attempt ref actor triggering_actor job", "INVALID_EXECUTION")
    policy = target["execution"]
    require(execution["repository"] == policy["repository"] and execution["workflow_ref"] == policy["workflow_ref"]
            and execution["job"] == policy["plan_job"]
            and execution["ref"] == policy["workflow_ref"].split("@", 1)[1]
            and all(is_digest(execution[k], 40) for k in ("workflow_sha", "commit_sha"))
            and integer(execution["run_attempt"], 1)
            and all(text(execution[k]) for k in ("run_id", "actor", "triggering_actor")), "EXECUTION_NOT_ADMITTED")
    require(terraform_version == target["terraform_version"], "TOOLCHAIN_CHANGED")
    foundation = _foundation(target, coordinator_status)
    inputs = json_bytes(application_inputs)
    require(isinstance(inputs, dict) and "jobs" in inputs and set(inputs) <= APPLICATION_INPUTS, "UNDECLARED_OR_PROTECTED_INPUT")
    publication = foundation["publication"]
    inputs.update({k: deepcopy(target[k]) for k in ("application_id", "cloud_name", "environment", "account_id",
                                                  "runtime_permissions_boundary_arns")})
    inputs["primary_region"] = target["region"]
    inputs["expected_publication"] = {k: publication[k] for k in ("name", "arn", "version", "foundation_revision")}
    inputs["expected_publication"]["value_sha256"] = publication["terraform_value_sha256"]
    jobs = deepcopy(coordinator_status.get("jobs", []))
    if "jobs" in coordinator_status:
        from job_release import check_application_inputs
        check_application_inputs(target, jobs, inputs)
    if "broker_artifact" in target:
        from broker_artifact import promoted_inputs
        from job_launchers import protected_inputs
        inputs["broker_lambda_package"] = promoted_inputs(
            target, source, foundation, inputs.get("admission_generation"),
            target_id=resolved["id"], proof=jobs[0] if jobs else None)
        inputs.update(protected_inputs(target, inputs["jobs"]))
    context = {"jobs_sha256": digest(jobs), "target_id": resolved["id"], "target_sha256": resolved["sha256"], "source": deepcopy(source),
               "foundation": foundation, "inputs_sha256": sha256(canonical(inputs)), "lockfile_sha256": sha256(lockfile),
               "workflow_sha": execution["workflow_sha"], "plan_job": policy["plan_job"], "apply_job": policy["apply_job"]}
    return {"resolved": deepcopy(resolved), "source": deepcopy(source), "execution": deepcopy(execution),
            "foundation": foundation, "jobs": jobs, "inputs": inputs, "context": context,
            "toolchain": {"terraform_version": terraform_version, "lockfile_sha256": sha256(lockfile)},
            "backend": {k: v for k, v in target["backend"].items() if k != "workspace"}}


def _bundle(data):
    require(isinstance(data, bytes) and len(data) <= MAX_BUNDLE_BYTES, "BUNDLE_SIZE_LIMIT")
    try:
        with ZipFile(BytesIO(data)) as archive:
            entries = archive.infolist()
            require(len(entries) == len(BUNDLE_FILES) and {e.filename for e in entries} == BUNDLE_FILES,
                    "UNEXPECTED_BUNDLE_FILES")
            require(sum(e.file_size for e in entries) <= MAX_BUNDLE_BYTES, "BUNDLE_SIZE_LIMIT")
            require(all(not e.is_dir() and not (e.flag_bits & 1)
                        and stat.S_IFMT(e.external_attr >> 16) in {0, stat.S_IFREG} for e in entries), "UNSAFE_BUNDLE_ENTRY")
            return {e.filename: archive.read(e) for e in entries}
    except (BadZipFile, OSError, RuntimeError, NotImplementedError):
        raise ManifestError("INVALID_BUNDLE") from None


def build_manifest(prepared, bundle, object_version):
    """Return candidate bytes, never approval. Upload the bundle before calling."""
    resolved = prepared["resolved"]
    target = resolved["configuration"]
    fields(object_version, "bucket key version_id", "INVALID_OBJECT_VERSION")
    require(object_version["bucket"] == target["artifacts"]["bucket"]
            and text(object_version["key"]) and object_version["key"].startswith(target["artifacts"]["key_prefix"])
            and len(object_version["key"]) > len(target["artifacts"]["key_prefix"])
            and text(object_version["version_id"]) and object_version["version_id"] != "null", "ARTIFACT_SCOPE_MISMATCH")
    files = _bundle(bundle)
    require(files[INPUT_FILE] == canonical(prepared["inputs"]), "INPUTS_CHANGED")
    require(sha256(files[LOCK_FILE]) == prepared["toolchain"]["lockfile_sha256"], "LOCKFILE_CHANGED")
    execution = prepared["execution"]
    expected_metadata = {
        "schema_version": 1, "plan_mode": resolved["mode"], "terraform_version": prepared["toolchain"]["terraform_version"],
        "github": {"commit_sha": execution["commit_sha"], "repository": execution["repository"],
                   "workflow_run_id": execution["run_id"], "workflow_run_attempt": str(execution["run_attempt"]),
                   "ref": execution["ref"], "actor": execution["actor"], "triggering_actor": execution["triggering_actor"],
                   "workflow_ref": execution["workflow_ref"]},
        "context": prepared["context"],
    }
    metadata = json_bytes(files[METADATA_FILE])
    require(isinstance(metadata, dict) and type(metadata.get("schema_version")) is int
            and canonical(metadata) == canonical(expected_metadata), "PLAN_CONTEXT_CHANGED")
    expected_checksums = "".join(f"{sha256(files[name])}  {name}\n" for name in (PLAN_FILE, TEXT_FILE, METADATA_FILE))
    require(files[CHECKSUM_FILE] == expected_checksums.encode("utf-8"), "PLAN_CHECKSUMS_CHANGED")
    manifest = {
        "schema_version": 2, "jobs": deepcopy(prepared["jobs"]), "kind": "application", "mode": resolved["mode"],
        "target": {k: deepcopy(resolved[k]) for k in ("id", "origin", "sha256", "configuration")},
        "source": deepcopy(prepared["source"]), "execution": deepcopy(execution),
        "inputs": {INPUT_FILE: sha256(files[INPUT_FILE])}, "toolchain": deepcopy(prepared["toolchain"]),
        "foundation": deepcopy(prepared["foundation"]),
        "artifact": {**object_version, "bundle_sha256": sha256(bundle), "plan_sha256": sha256(files[PLAN_FILE]),
                     "files": {name: sha256(files[name]) for name in sorted(files)}},
    }
    return canonical(manifest)


@dataclass(frozen=True)
class VerifiedApproval:
    """Independently authenticated approval, NOT a deserializer for caller JSON.

    Live workflow integration must establish the provenance and retained evidence.
    The offline tests deliberately supply synthetic instances of this dependency.
    """
    reference: dict
    manifest_sha256: str
    executor: dict


def executor_binding(prepared):
    return {**{k: prepared["execution"][k] for k in ("repository", "workflow_ref", "workflow_sha", "run_id", "run_attempt")},
            "job": prepared["resolved"]["configuration"]["execution"]["apply_job"]}


def verify_release(manifest_bytes, *, prepared, approval, executor, bundle, downloaded_object):
    """Compare against independently prepared facts; return a non-authorizing binding.

    Rebuild prepared from CURRENT protected configuration, admitted source,
    authenticated execution, and the coordinator's approved planning publication.
    executor is the independently authenticated current Apply-job identity;
    downloaded_object is an independently observed exact-version download receipt.
    Do not derive these expected values from the manifest being checked.
    """
    return _verify_release(manifest_bytes, prepared, approval, executor, bundle, downloaded_object,
                           executor_binding(prepared))


def verify_launcher_release(manifest_bytes, *, prepared, approval, executor, bundle, downloaded_object):
    """A promotion requires its own approval. Never relabel an approved Apply binding."""
    expected = executor_binding(prepared)
    require(expected["job"] == "apply" and prepared["resolved"]["mode"] == "apply"
            and integer(expected["run_attempt"], 1) and expected["run_attempt"] == 1,
            "INVALID_PROMOTION_EXECUTOR")
    return _verify_release(manifest_bytes, prepared, approval, executor, bundle, downloaded_object,
                           dict(expected, job="promote-launcher"))


def _verify_release(manifest_bytes, prepared, approval, executor, bundle, downloaded_object, expected_executor):
    require(isinstance(approval, VerifiedApproval), "INDEPENDENT_APPROVAL_REQUIRED")
    fields(approval.reference, "uri sha256", "INVALID_APPROVAL_REFERENCE")
    require(text(approval.reference["uri"]) and is_digest(approval.reference["sha256"])
            and sha256(manifest_bytes) == approval.manifest_sha256
            and canonical(approval.executor) == canonical(expected_executor)
            and canonical(executor) == canonical(expected_executor), "APPROVAL_BINDING_MISMATCH")
    manifest = json_bytes(manifest_bytes)
    require(isinstance(manifest, dict) and type(manifest.get("schema_version")) is int
            and manifest["schema_version"] == 2 and isinstance(manifest.get("target"), dict), "INVALID_MANIFEST")
    expected = json_bytes(build_manifest(prepared, bundle, downloaded_object))
    # Unrelated registry edits may advance its commit. The selected entry must
    # still match exactly; retain the independently approved historical origin.
    origin = manifest.get("target", {}).get("origin")
    fields(origin, "repository revision", "INVALID_CONFIGURATION_ORIGIN")
    require(origin["repository"] == expected["target"]["origin"]["repository"]
            and is_digest(origin["revision"], 40), "CONFIGURATION_ORIGIN_CHANGED")
    expected["target"]["origin"] = origin
    require(canonical(manifest) == canonical(expected), "MANIFEST_CHANGED")
    target = prepared["resolved"]["configuration"]
    binding = {
        "schema_version": 2, "jobs": deepcopy(prepared["jobs"]), "scope": scope(target), "kind": "application", "mode": manifest["mode"],
        "target_id": manifest["target"]["id"],
        "backend": {k: target["backend"][k] for k in ("bucket", "key", "region", "workspace")},
        "executor": expected_executor, "source_revision": prepared["source"]["revision"],
        "approval": deepcopy(approval.reference),
        "artifact": {k: manifest["artifact"][k] for k in ("bucket", "key", "version_id", "bundle_sha256", "plan_sha256")},
        "foundation": deepcopy(prepared["foundation"]),
    }
    return {"schema_version": 1, "status": "VERIFIED", "execution_allowed": False,
            "manifest_sha256": sha256(manifest_bytes), "binding": binding}

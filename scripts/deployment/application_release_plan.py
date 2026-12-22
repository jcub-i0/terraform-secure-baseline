#!/usr/bin/env python3
"""Protected Plan workflow adapter. AWS jobs remain disabled in application-release.yml.

Only protected workflow code may supply the environment/handoffs consumed here.
This runner produces candidates, never approvals, reservations or execution claims.
Application Terraform, providers and modules are reviewed privileged code.
"""

import argparse
import base64
from io import BytesIO
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import quote
from urllib.request import Request, HTTPRedirectHandler, build_opener
from zipfile import ZipFile, ZIP_DEFLATED

import release_coordinator as rc
import release_manifest as rm

ROOT = Path(__file__).resolve().parents[2]
INPUT_SOURCE = "application-inputs.json"
IDENTITY_KEYS = {
    "repository": "GITHUB_REPOSITORY", "workflow_ref": "GITHUB_WORKFLOW_REF",
    "workflow_sha": "GITHUB_WORKFLOW_SHA", "commit_sha": "GITHUB_SHA",
    "run_id": "GITHUB_RUN_ID", "ref": "GITHUB_REF", "actor": "GITHUB_ACTOR",
    "triggering_actor": "GITHUB_TRIGGERING_ACTOR", "job": "GITHUB_JOB",
}


def identity(env):
    rm.require(env.get("GITHUB_EVENT_NAME") == "workflow_dispatch"
               and env.get("RELEASE_REF_PROTECTED") == "true", "UNPROTECTED_WORKFLOW")
    result = {key: env[value] for key, value in IDENTITY_KEYS.items()}
    result["run_attempt"] = int(env["GITHUB_RUN_ATTEMPT"])
    rm.require(result["run_id"].isdigit() and result["run_attempt"] > 0
               and all(rc.is_digest(result[k], 40) for k in ("workflow_sha", "commit_sha")), "INVALID_EXECUTION")
    # Partial reruns can inherit outputs, including grants, from an earlier attempt.
    # Retry through a fresh dispatch, Plan and approval instead.
    rm.require(result["run_attempt"] == 1, "FRESH_DISPATCH_REQUIRED")
    return result


def select_target(registry, coordinators, target_id, source_ref, execution):
    resolved = rm.resolve_target(registry, origin={"repository": execution["repository"],
                                 "revision": execution["commit_sha"]}, target_id=target_id, mode="apply")
    target = resolved["configuration"]
    policy = target["execution"]
    rm.require(execution["repository"] == policy["repository"]
               and execution["workflow_ref"] == policy["workflow_ref"]
               and execution["ref"] == policy["workflow_ref"].split("@", 1)[1]
               and policy["plan_job"] == "plan" and policy["apply_job"] == "apply", "WORKFLOW_CHANGED")
    # This first workflow admits branch heads. Tag/release admission is separate policy work.
    rm.require(source_ref in target["source"]["allowed_refs"] and source_ref.startswith("refs/heads/"), "SOURCE_NOT_ADMITTED")
    repo = target["source"]["repository"]
    rm.require(re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo) is not None, "INVALID_SOURCE_REPOSITORY")
    coordinator = rm.json_bytes(coordinators)[target["coordination"]["table_arn"]]
    rm.fields(coordinator, "environment cmk_arn", "INVALID_COORDINATOR_CONFIGURATION")
    rm.require(rc.text(coordinator["environment"]) and coordinator["environment"].lower() not in
               {policy["plan_environment"].lower(), policy["apply_environment"].lower()}, "SHARED_COORDINATOR_ENVIRONMENT")
    partition = target["coordination"]["table_arn"].split(":")[1]
    prefix = f"arn:{partition}:kms:{target['region']}:{target['account_id']}:key/"
    rm.require(coordinator["cmk_arn"].startswith(prefix) and len(coordinator["cmk_arn"]) > len(prefix)
               and not any(c in coordinator["cmk_arn"] for c in "*?"), "INVALID_COORDINATOR_KEY")
    return {"resolved": resolved, "coordinator": coordinator, "source_ref": source_ref}


def status_policy(selected):
    if 'job_targets' in selected:
        from job_release import status_policy as job_status_policy
        return job_status_policy(selected)
    target = selected["resolved"]["configuration"]
    table = target["coordination"]["table_arn"]
    suffix = "amazonaws.com.cn" if table.split(":")[1] == "aws-cn" else "amazonaws.com"
    return {"Version": "2012-10-17", "Statement": [
        {"Effect": "Allow", "Action": "dynamodb:GetItem", "Resource": table},
        {"Effect": "Allow", "Action": ["kms:Decrypt", "kms:DescribeKey"],
         "Resource": selected["coordinator"]["cmk_arn"], "Condition": {"StringEquals": {
             "kms:ViaService": f"dynamodb.{target['region']}.{suffix}", "kms:CallerAccount": target["account_id"]}}},
    ]}


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise rm.ManifestError("GITHUB_REDIRECT_REFUSED")


def github_request(path, token, method="GET"):
    request = Request("https://api.github.com/" + path, method=method, headers={
        "Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "terraform-secure-baseline-release"})
    with build_opener(NoRedirect()).open(request, timeout=30) as response:
        return response.read()


def resolve_source(selected, token, fetch=github_request):
    target = selected["resolved"]["configuration"]
    repo = target["source"]["repository"]
    ref = selected["source_ref"]
    branch = rm.json_bytes(fetch(f"repos/{repo}/branches/{quote(ref.removeprefix('refs/heads/'), safe='')}", token))
    rm.require(branch.get("protected") is True and rc.is_digest(branch.get("commit", {}).get("sha"), 40),
               "SOURCE_BRANCH_NOT_PROTECTED")
    return {"repository": repo, "root": target["source"]["root"], "ref": ref, "revision": branch["commit"]["sha"]}


def observe_status(selected, store, client=None):
    target = selected["resolved"]["configuration"]
    context = rc.TrustedContext(rm.scope(target), target["coordination"]["parameter_name"], frozenset({"status"}))
    observed = rc.Coordinator(store, context, lambda _: None).execute("status")
    rm._foundation(target, observed)
    result = {k: observed[k] for k in ("schema_version", "command", "status", "execution_allowed", "scope",
                                      "eligibility", "eligibility_epoch", "publication")}
    if 'job_targets' in selected:
        from job_release import observe
        result['jobs'] = observe(selected['job_targets'], client)[0]
    return result


def check_role(sts, expected):
    observed = sts.get_caller_identity()
    parts = expected.split(":", 5)
    prefix = f"arn:{parts[1]}:sts::{parts[4]}:assumed-role/{expected.rsplit('/', 1)[1]}/"
    rm.require(observed["Account"] == parts[4] and observed["Arn"].startswith(prefix), "AWS_IDENTITY_CHANGED")


def aws_session(env, region, expected_role):
    import boto3
    from botocore.config import Config

    # Explicit credentials only; never resolve profiles, instance roles or web-identity fallback here.
    credentials = [env[k] for k in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN")]
    rm.require(all(credentials), "AWS_CREDENTIALS_REQUIRED")
    session = boto3.Session(aws_access_key_id=credentials[0], aws_secret_access_key=credentials[1],
                            aws_session_token=credentials[2], region_name=region)
    config = Config(retries={"total_max_attempts": 1}, connect_timeout=10, read_timeout=30,
                    ignore_configured_endpoint_urls=True)
    check_role(session.client("sts", config=config), expected_role)
    return lambda service: session.client(service, config=config)


def regular_bytes(path):
    rm.require(path.is_file() and not path.is_symlink(), "REGULAR_FILE_REQUIRED")
    return path.read_bytes()


def write_private(path, value):
    with path.open("xb") as output:
        os.chmod(path, 0o600)
        output.write(value)


def git_head(checkout):
    return subprocess.check_output(["git", "-C", str(checkout), "rev-parse", "HEAD"], stderr=subprocess.DEVNULL).decode().strip()


def git_clean(checkout):
    return subprocess.run(["git", "-C", str(checkout), "diff", "--quiet", "HEAD", "--"],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False).returncode == 0


def prepare(selected, source, status, execution, checkout):
    rm.require(git_head(checkout) == source["revision"] and git_clean(checkout), "SOURCE_CHECKOUT_CHANGED")
    root = rm.checkout_root(checkout, source["root"])
    # Defaults remain in reviewed .tf code; all explicit root inputs use one JSON file.
    forbidden = [p for p in root.iterdir() if p.name in {"terraform.tfvars", "terraform.tfvars.json"}
                 or p.name.endswith((".auto.tfvars", ".auto.tfvars.json", ".tfstate", ".tfstate.backup"))]
    rm.require(not forbidden, "AMBIENT_ROOT_INPUTS")
    prepared = rm.prepare_plan(selected["resolved"], source=source, execution=execution,
                               coordinator_status=status, application_inputs=regular_bytes(root / INPUT_SOURCE),
                               lockfile=regular_bytes(root / rm.LOCK_FILE),
                               terraform_version=selected["resolved"]["configuration"]["terraform_version"])
    return root, prepared


def terraform_environment(env, work, target):
    # Do not pass GitHub tokens, OIDC request endpoints, TF_VAR/TF_CLI_ARGS, AWS profiles,
    # credential-process settings, endpoint overrides or caller Terraform CLI configuration.
    result = {k: env[k] for k in ("PATH", "HOME") if k in env}
    result.update({k: env[k] for k in (*IDENTITY_KEYS.values(), "GITHUB_RUN_ATTEMPT",
                                      "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN")})
    result.update({"TF_IN_AUTOMATION": "true", "TF_INPUT": "false", "TF_WORKSPACE": "default",
                   "TF_CLI_CONFIG_FILE": str(work / "terraform.rc"), "CHECKPOINT_DISABLE": "1",
                   "AWS_REGION": target["region"], "AWS_DEFAULT_REGION": target["region"],
                   "AWS_CONFIG_FILE": "/dev/null", "AWS_SHARED_CREDENTIALS_FILE": "/dev/null",
                   "AWS_EC2_METADATA_DISABLED": "true", "TMPDIR": str(work / "tmp"),
                   "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"})
    return result


def verify_backend(root, expected):
    backend = rm.json_bytes(regular_bytes(root / ".terraform/terraform.tfstate"))["backend"]
    rm.require(backend["type"] == "s3", "BACKEND_CHANGED")
    actual = backend["config"]
    rm.require(all(rc.canonical(actual.get(k)) == rc.canonical(v) for k, v in expected.items()), "BACKEND_CHANGED")
    # These settings redirect credential/account/endpoint selection beyond the protected backend.
    selectors = {"profile", "access_key", "secret_key", "token", "role_arn", "assume_role",
                 "assume_role_with_web_identity", "shared_credentials_file", "shared_credentials_files",
                 "shared_config_files", "skip_credentials_validation", "skip_requesting_account_id"}
    def populated(value):
        if isinstance(value, dict):
            return any(populated(v) for v in value.values())
        if isinstance(value, list):
            return any(populated(v) for v in value)
        return bool(value)
    rm.require(not any(populated(v) for k, v in actual.items() if k in selectors or "endpoint" in k),
               "BACKEND_AUTHORITY_OVERRIDE")


def run_plan(selected, source, status, execution, checkout, work, env, helper, run=subprocess.run):
    root, prepared = prepare(selected, source, status, execution, checkout)
    rm.require(not (root / ".terraform").exists(), "REUSED_TERRAFORM_DIRECTORY")
    work.mkdir(mode=0o700)  # Exclusive per run/attempt; never adopt prior output.
    (work / "tmp").mkdir(mode=0o700)
    write_private(work / "terraform.rc", b'disable_checkpoint = true\n')
    write_private(work / "backend.tfbackend.json", rc.canonical(prepared["backend"]))
    write_private(work / rm.INPUT_FILE, rc.canonical(prepared["inputs"]))
    write_private(work / rm.LOCK_FILE, regular_bytes(root / rm.LOCK_FILE))
    child_env = terraform_environment(env, work, selected["resolved"]["configuration"])
    # The helper's readable output and provider diagnostics must not enter Actions logs.
    with (work / "terraform.log").open("xb") as log:
        os.chmod(work / "terraform.log", 0o600)
        def execute(argv):
            run(argv, env=child_env, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, check=True)
        execute(["terraform", f"-chdir={root}", "init", "-input=false", "-no-color", "-reconfigure",
                 "-lockfile=readonly", f"-backend-config={work / 'backend.tfbackend.json'}"])
        verify_backend(root, prepared["backend"])
        execute(["bash", str(helper), "create", "--mode", "apply", "--working-directory", str(root),
                 "--artifact-directory", str(work), "--artifact-basename", "application",
                 "--context-json", rc.canonical(prepared["context"]).decode(), "--var-file", str(work / rm.INPUT_FILE)])
    if prepared['jobs']:
        with (work / 'planned.json').open('xb') as output, (work / 'terraform.log').open('ab') as log:
            os.chmod(work / 'planned.json', 0o600)
            run(['terraform', f'-chdir={root}', 'show', '-json', str(work / rm.PLAN_FILE)], env=child_env,
                stdin=subprocess.DEVNULL, stdout=output, stderr=log, check=True)
        from job_release import plan_inventory
        planned = rm.json_bytes(regular_bytes(work / 'planned.json'))
        plan_inventory(planned, prepared, foundation=False)
        target = prepared['resolved']['configuration']
        if 'broker_artifact' in target and target['broker_artifact']['manifest']['schema_version'] == 2:
            import job_launchers
            job_launchers.verify(planned['planned_values'], prepared, output_changes=planned.get('output_changes'),
                                 resource_changes=planned.get('resource_changes', []),
                                 resource_drift=planned.get('resource_drift', []))
    rm.require(regular_bytes(root / rm.LOCK_FILE) == regular_bytes(work / rm.LOCK_FILE), "LOCKFILE_CHANGED")
    _, after = prepare(selected, source, status, execution, checkout)
    rm.require(rc.canonical(after) == rc.canonical(prepared), "PLAN_INPUTS_CHANGED")
    write_private(work / "prepared.json", rc.canonical(prepared))
    output = BytesIO()
    with ZipFile(output, "w", compression=ZIP_DEFLATED) as bundle:
        for name in sorted(rm.BUNDLE_FILES):
            bundle.writestr(name, regular_bytes(work / name))
    write_private(work / "plan.zip", output.getvalue())


def publish(selected, source, status, execution, checkout, work, s3):
    _, prepared = prepare(selected, source, status, execution, checkout)
    rm.require(rc.canonical(prepared) == regular_bytes(work / "prepared.json"), "PREPARED_CONTEXT_CHANGED")
    bundle = regular_bytes(work / "plan.zip")
    artifacts = selected["resolved"]["configuration"]["artifacts"]
    prefix = f"{artifacts['key_prefix']}{execution['run_id']}/{execution['run_attempt']}/"
    receipt = {"bucket": artifacts["bucket"], "key": prefix + "plan.zip", "version_id": "preflight"}
    rm.build_manifest(prepared, bundle, receipt)

    def put(key, body, content_type):
        checksum = base64.b64encode(bytes.fromhex(rm.sha256(body))).decode()
        response = s3.put_object(Bucket=artifacts["bucket"], Key=key, Body=body, ContentType=content_type,
                                 ServerSideEncryption="aws:kms", SSEKMSKeyId=artifacts["kms_key_id"],
                                 BucketKeyEnabled=True, ChecksumSHA256=checksum)
        rm.require(response.get("ResponseMetadata", {}).get("HTTPStatusCode") == 200
                   and response["ResponseMetadata"].get("RetryAttempts") == 0
                   and rc.text(response.get("VersionId")) and response["VersionId"] != "null"
                   and response.get("ChecksumSHA256") == checksum
                   and response.get("ServerSideEncryption") == "aws:kms"
                   and response.get("SSEKMSKeyId") == artifacts["kms_key_id"]
                   and response.get("BucketKeyEnabled") is True, "UPLOAD_NOT_ACKNOWLEDGED")
        return {"bucket": artifacts["bucket"], "key": key, "version_id": response["VersionId"]}

    receipt = put(receipt["key"], bundle, "application/zip")
    manifest = rm.build_manifest(prepared, bundle, receipt)
    manifest_receipt = put(prefix + "manifest.json", manifest, "application/json")
    return {"schema_version": 1, "status": "CANDIDATE", "execution_allowed": False,
            "target_id": selected["resolved"]["id"], "source_revision": source["revision"],
            "executor": rm.executor_binding(prepared), "bundle": receipt,
            "manifest": {**manifest_receipt, "sha256": rm.sha256(manifest)}}


def emit(name, value, env):
    value = rc.canonical(value).decode() if not isinstance(value, str) else value
    rm.require("\n" not in value and "\r" not in value, "UNSAFE_JOB_OUTPUT")
    with Path(env["GITHUB_OUTPUT"]).open("a") as output:
        output.write(f"{name}={value}\n")


def load_selected(env):
    execution = identity(env)
    rm.require(git_head(ROOT) == execution["commit_sha"], "PLATFORM_CHECKOUT_CHANGED")
    selected = select_target((ROOT / ".github/application-release/targets.json").read_bytes(),
                             (ROOT / ".github/application-release/coordinators.json").read_bytes(),
                             env["RELEASE_TARGET"], env["RELEASE_SOURCE_REF"], execution)
    from job_release import load, verify_selection
    selected['job_targets'] = load(selected, ROOT)
    if env.get('RELEASE_STATUS'):
        verify_selection(rc.read_json(env['RELEASE_STATUS'])['jobs'], selected['job_targets'], rm.scope(selected['resolved']['configuration']))
    return selected, execution


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("select", "resolve", "status", "plan", "publish", "revoke-source-token"))
    args = parser.parse_args()
    env = os.environ
    try:
        if args.command == "revoke-source-token":
            github_request("installation/token", env["SOURCE_READ_TOKEN"], method="DELETE")
            return 0
        selected, execution = load_selected(env)
        target = selected["resolved"]["configuration"]
        if args.command == "select":
            from job_release import coordinator_policy
            emit("selected", selected, env)
            emit("source_owner", target["source"]["repository"].split("/")[0], env)
            emit("source_name", target["source"]["repository"].split("/")[1], env)
            emit("status_policy", status_policy(selected), env)
            emit("coordinator_policy", coordinator_policy(), env)
        elif args.command == "resolve":
            emit("source", resolve_source(selected, env["SOURCE_READ_TOKEN"]), env)
        elif args.command == "status":
            client = aws_session(env, target["region"], target["coordination"]["coordinator_role_arn"])
            store = rc.DynamoStore(client("dynamodb"), target["coordination"]["table_arn"])
            emit("status", observe_status(selected, store, client("dynamodb")), env)
        else:
            source = rc.read_json(env["RELEASE_SOURCE"])
            status = rc.read_json(env["RELEASE_STATUS"])
            checkout = ROOT.parent / "application"
            work = Path(env["RUNNER_TEMP"]) / f"application-release-{execution['run_id']}-{execution['run_attempt']}"
            role = target["execution"]["plan_role_arn"] if args.command == "plan" else target["artifacts"]["upload_role_arn"]
            client = aws_session(env, target["region"], role)
            if args.command == "plan":
                run_plan(selected, source, status, execution, checkout, work, env,
                         ROOT / "scripts/deployment/terraform-plan-artifact.sh")
            else:
                handoff = publish(selected, source, status, execution, checkout, work, client("s3"))
                emit("handoff", handoff, env)
                with Path(env["GITHUB_STEP_SUMMARY"]).open("a") as summary:
                    summary.write("Candidate application plan; no approval or execution authority. "
                                  "Review these exact versions using authorized S3 access; "
                                  "detailed plan contents remain in protected storage.\n\n```json\n"
                                  + rc.canonical(handoff).decode() + "\n```\n")
        return 0
    except rm.ManifestError as error:
        print(f"Application release Plan rejected: {error}", file=sys.stderr)
        return 1
    except Exception:
        # SDK, provider and parser diagnostics can contain credentials or application data.
        print("Application release Plan failed; no approval or execution authority was issued.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

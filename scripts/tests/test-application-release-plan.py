#!/usr/bin/env python3
"""Offline Plan integration: fake Terraform, in-memory coordination, SDK stubs."""

import base64
from copy import deepcopy
import importlib.util
from io import BytesIO, StringIO
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/deployment"))
import application_release_plan as runner
import release_coordinator as rc
import release_manifest as rm

spec = importlib.util.spec_from_file_location("manifest_fixtures", ROOT / "scripts/tests/test-release-manifest.py")
fixtures = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixtures)
REGISTRY = fixtures.REGISTRY
EXECUTION = dict(fixtures.EXECUTION, commit_sha="a" * 40)
TARGET = json.loads(REGISTRY)["targets"]["reports-dev"]
COORDINATORS = rc.canonical({TARGET["coordination"]["table_arn"]: {
    "environment": "unit-dev-release-coordinator",
    "cmk_arn": "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"}})


class PlanTests(unittest.TestCase):
    def setUp(self):
        self.selected = runner.select_target(REGISTRY, COORDINATORS, "reports-dev", "refs/heads/main", EXECUTION)
        self.status = fixtures.status(TARGET)
        self.source = deepcopy(fixtures.SOURCE)
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)
        self.checkout = self.directory / "application"
        self.root = self.checkout / "infra/jobs"
        self.root.mkdir(parents=True)
        (self.root / runner.INPUT_SOURCE).write_bytes(fixtures.INPUTS)
        (self.root / rm.LOCK_FILE).write_bytes(fixtures.LOCKFILE)
        self.work = self.directory / "candidate"
        self.env = {value: str(EXECUTION[key]) for key, value in runner.IDENTITY_KEYS.items()}
        self.env.update({"GITHUB_RUN_ATTEMPT": "1", "GITHUB_EVENT_NAME": "workflow_dispatch",
                         "RELEASE_REF_PROTECTED": "true", "PATH": os.environ["PATH"], "HOME": str(self.directory),
                         "AWS_ACCESS_KEY_ID": "dummy", "AWS_SECRET_ACCESS_KEY": "dummy", "AWS_SESSION_TOKEN": "dummy"})
        self.head = patch.object(runner, "git_head", return_value=self.source["revision"])
        self.head.start()
        self.addCleanup(self.head.stop)
        self.clean = patch.object(runner, "git_clean", return_value=True)
        self.clean.start()
        self.addCleanup(self.clean.stop)

    def prepared(self):
        return runner.prepare(self.selected, self.source, self.status, EXECUTION, self.checkout)[1]

    def stage(self):
        self.work.mkdir()
        prepared = self.prepared()
        (self.work / "prepared.json").write_bytes(rc.canonical(prepared))
        (self.work / "plan.zip").write_bytes(fixtures.package(fixtures.files_for(prepared)))
        return prepared

    def publish(self, s3):
        return runner.publish(self.selected, self.source, self.status, EXECUTION, self.checkout, self.work, s3)

    def test_dispatch_requires_protected_workflow_context(self):
        self.assertEqual(runner.identity(self.env), EXECUTION)
        for key, value in (("RELEASE_REF_PROTECTED", "false"), ("GITHUB_EVENT_NAME", "pull_request")):
            with self.subTest(key=key), self.assertRaises(rm.ManifestError):
                runner.identity(dict(self.env, **{key: value}))

    def test_target_rejects_workflow_substitution_and_unregistered_source(self):
        for values in ({"execution": dict(EXECUTION, repository="attacker/platform")},
                       {"execution": dict(EXECUTION, workflow_ref="example/platform/.github/workflows/other.yml@refs/heads/main")},
                       {"source_ref": "refs/heads/feature"}, {"target_id": "unknown"}):
            kwargs = dict(registry=REGISTRY, coordinators=COORDINATORS, target_id="reports-dev",
                          source_ref="refs/heads/main", execution=EXECUTION)
            kwargs.update(values)
            with self.subTest(values=values), self.assertRaises(rm.ManifestError):
                runner.select_target(**kwargs)

    def test_coordinator_identity_cannot_reuse_application_environment_or_foreign_key(self):
        for change in ({"environment": TARGET["execution"]["plan_environment"]},
                       {"cmk_arn": "arn:aws:kms:us-east-1:999999999999:key/other"}):
            config = json.loads(COORDINATORS)
            config[TARGET["coordination"]["table_arn"]].update(change)
            with self.subTest(change=change), self.assertRaises(rm.ManifestError):
                runner.select_target(REGISTRY, rc.canonical(config), "reports-dev", "refs/heads/main", EXECUTION)

    def test_source_revision_is_observed_from_allowed_protected_branch(self):
        fetch = Mock(return_value=rc.canonical({"protected": True, "commit": {"sha": "b" * 40}}))
        self.assertEqual(runner.resolve_source(self.selected, "synthetic-token", fetch), self.source)
        fetch.assert_called_once_with("repos/example/application/branches/main", "synthetic-token")
        fetch.return_value = rc.canonical({"protected": False, "commit": {"sha": "b" * 40}})
        with self.assertRaisesRegex(rm.ManifestError, "SOURCE_BRANCH_NOT_PROTECTED"):
            runner.resolve_source(self.selected, "synthetic-token", fetch)

    def test_github_redirect_does_not_forward_source_credentials(self):
        with self.assertRaises(rm.ManifestError):
            runner.NoRedirect().redirect_request(None, None, 302, "redirect", {}, "https://elsewhere.invalid")

    def test_status_reads_without_mutating_or_initializing(self):
        record = {"pk": "ENVIRONMENT", "schema_version": 1, "scope": rm.scope(TARGET), "revision": 10,
                  "eligibility": "ELIGIBLE", "eligibility_epoch": 4, "publication": self.status["publication"],
                  "active_operation_id": None, "updated_at": "synthetic"}
        store = rc.MemoryStore([record])
        before = deepcopy(store.read(["ENVIRONMENT"]))
        store.commit = Mock(side_effect=AssertionError("status must not write"))
        result = runner.observe_status(self.selected, store)
        self.assertFalse(result["execution_allowed"])
        self.assertEqual(result["publication"], self.status["publication"])
        self.assertEqual(store.read(["ENVIRONMENT"]), before)
        store.commit.assert_not_called()
        with self.assertRaises(rm.ManifestError):
            runner.observe_status(self.selected, rc.MemoryStore([]))
        record.update(eligibility="BLOCKED", publication=None)
        with self.assertRaises(rm.ManifestError):
            runner.observe_status(self.selected, rc.MemoryStore([record]))

    def test_status_session_policy_contains_only_exact_reads(self):
        policy = runner.status_policy(self.selected)
        actions = {a for statement in policy["Statement"] for a in
                   ([statement["Action"]] if isinstance(statement["Action"], str) else statement["Action"])}
        self.assertEqual(actions, {"dynamodb:GetItem", "kms:Decrypt", "kms:DescribeKey"})
        self.assertEqual(policy["Statement"][0]["Resource"], TARGET["coordination"]["table_arn"])
        self.assertTrue(all("*" not in s["Resource"] for s in policy["Statement"]))

    def test_aws_identity_requires_expected_account_and_role(self):
        sts = Mock()
        sts.get_caller_identity.return_value = {"Account": "123456789012", "Arn": "arn:aws:sts::123456789012:assumed-role/application-plan/session"}
        runner.check_role(sts, TARGET["execution"]["plan_role_arn"])
        with self.assertRaises(rm.ManifestError):
            runner.check_role(sts, TARGET["execution"]["apply_role_arn"])
        sts.get_caller_identity.return_value["Account"] = "999999999999"
        with self.assertRaises(rm.ManifestError):
            runner.check_role(sts, TARGET["execution"]["plan_role_arn"])

    def test_child_environment_drops_tokens_and_ambient_overrides(self):
        polluted = dict(self.env, TF_VAR_jobs="unapproved", TF_CLI_ARGS="-lock=false", AWS_PROFILE="admin",
                        AWS_ENDPOINT_URL="https://elsewhere.invalid", GITHUB_TOKEN="secret",
                        ACTIONS_ID_TOKEN_REQUEST_TOKEN="oidc", TF_CLI_CONFIG_FILE="unapproved.rc")
        result = runner.terraform_environment(polluted, self.work, TARGET)
        for key in set(polluted) - set(self.env) - {"TF_CLI_CONFIG_FILE"}:
            self.assertNotIn(key, result)
        self.assertEqual(result["TF_CLI_CONFIG_FILE"], str(self.work / "terraform.rc"))
        self.assertEqual(result["AWS_SHARED_CREDENTIALS_FILE"], "/dev/null")
        self.assertEqual(result["TF_WORKSPACE"], "default")

    def test_plan_rejects_unexpected_checkout_and_automatic_variable_files(self):
        with patch.object(runner, "git_head", return_value="e" * 40), self.assertRaises(rm.ManifestError):
            self.prepared()
        with patch.object(runner, "git_clean", return_value=False), self.assertRaises(rm.ManifestError):
            self.prepared()
        for name in ("terraform.tfvars", "terraform.tfvars.json", "override.auto.tfvars", "override.auto.tfvars.json", "terraform.tfstate"):
            path = self.root / name
            path.write_text("{}")
            with self.subTest(name=name), self.assertRaisesRegex(rm.ManifestError, "AMBIENT_ROOT_INPUTS"):
                self.prepared()
            path.unlink()

    def test_plan_rejects_symlinked_inputs_and_protected_overrides(self):
        path = self.root / runner.INPUT_SOURCE
        path.unlink()
        path.symlink_to(self.root / rm.LOCK_FILE)
        with self.assertRaises(rm.ManifestError):
            self.prepared()
        path.unlink()
        path.write_text('{"jobs": {}, "account_id": "999999999999"}')
        with self.assertRaises(rm.ManifestError):
            self.prepared()

    def test_effective_backend_rejects_target_and_authority_substitution(self):
        (self.root / ".terraform").mkdir()
        path = self.root / ".terraform/terraform.tfstate"
        expected = self.prepared()["backend"]
        for update in ({}, {"endpoints": {"s3": None}, "profile": None}, {"bucket": "other-state"}, {"profile": "admin"}, {"assume_role": {"role_arn": "other"}},
                       {"endpoints": {"s3": "https://elsewhere.invalid"}}, {"skip_requesting_account_id": True}):
            path.write_bytes(rc.canonical({"backend": {"type": "s3", "config": dict(expected, **update)}}))
            if update and update != {"endpoints": {"s3": None}, "profile": None}:
                with self.subTest(update=update), self.assertRaises(rm.ManifestError):
                    runner.verify_backend(self.root, expected)
            else:
                runner.verify_backend(self.root, expected)

    def test_run_plan_uses_explicit_inputs_and_captures_sensitive_output(self):
        binary = self.directory / "bin"
        binary.mkdir()
        fake = binary / "terraform"
        fake.write_text('''#!/usr/bin/env python3
import json, pathlib, sys
args = sys.argv[1:]
if args == ['version', '-json']:
    print('{"terraform_version":"1.17.1"}')
    raise SystemExit(0)
root = pathlib.Path(args.pop(0).split('=', 1)[1])
command = args.pop(0)
if command == 'init':
    assert '-lockfile=readonly' in args and '-reconfigure' in args
    cfg = pathlib.Path(next(a.split('=', 1)[1] for a in args if a.startswith('-backend-config=')))
    assert cfg.suffix == '.json'
    (root / '.terraform').mkdir()
    (root / '.terraform/terraform.tfstate').write_text(json.dumps({'backend': {'type':'s3', 'config':json.loads(cfg.read_text())}}))
elif command == 'plan':
    inputs = pathlib.Path(next(a.split('=', 1)[1] for a in args if a.startswith('-var-file=')))
    assert json.loads(inputs.read_text())['account_id'] == '123456789012'
    pathlib.Path(next(a.split('=', 1)[1] for a in args if a.startswith('-out='))).write_bytes(b'plan-bytes')
    print('sensitive-provider-output')
elif command == 'show':
    print('{}' if '-json' in args else 'sensitive-readable-plan')
else:
    raise AssertionError(command)
''')
        fake.chmod(0o700)
        env = dict(self.env, PATH=f"{binary}:{self.env['PATH']}")
        runner.run_plan(self.selected, self.source, self.status, EXECUTION, self.checkout, self.work, env,
                        ROOT / "scripts/deployment/terraform-plan-artifact.sh")
        with ZipFile(BytesIO((self.work / "plan.zip").read_bytes())) as archive:
            self.assertEqual(set(archive.namelist()), rm.BUNDLE_FILES)
            self.assertEqual(archive.read(rm.INPUT_FILE), rc.canonical(self.prepared()["inputs"]))
        self.assertIn("sensitive-provider-output", (self.work / "terraform.log").read_text())
        self.assertEqual((self.work / "terraform.log").stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.work.stat().st_mode & 0o777, 0o700)
        with self.assertRaisesRegex(rm.ManifestError, "REUSED_TERRAFORM_DIRECTORY"):
            runner.run_plan(self.selected, self.source, self.status, EXECUTION, self.checkout, self.directory / "second", env,
                            ROOT / "scripts/deployment/terraform-plan-artifact.sh")

    def test_failed_terraform_does_not_create_publishable_candidate(self):
        def fail(*args, **kwargs):
            raise subprocess.CalledProcessError(1, "terraform")
        with self.assertRaises(subprocess.CalledProcessError):
            runner.run_plan(self.selected, self.source, self.status, EXECUTION, self.checkout, self.work, self.env,
                            ROOT / "scripts/deployment/terraform-plan-artifact.sh", run=fail)
        self.assertFalse((self.work / "prepared.json").exists())
        self.assertFalse((self.work / "plan.zip").exists())

    def test_publish_uses_real_sdk_shapes_and_exact_versions(self):
        import boto3
        from botocore.config import Config
        from botocore.stub import Stubber
        prepared = self.stage()
        s3 = boto3.client("s3", region_name="us-east-1", aws_access_key_id="dummy", aws_secret_access_key="dummy",
                          aws_session_token="dummy", config=Config(retries={"total_max_attempts": 1}))
        bundle = (self.work / "plan.zip").read_bytes()
        receipt = {"bucket": TARGET["artifacts"]["bucket"], "key": "plans/reports/123/1/plan.zip", "version_id": "bundle-version"}
        manifest = rm.build_manifest(prepared, bundle, receipt)
        with Stubber(s3) as stub:
            for key, body, content, version in ((receipt["key"], bundle, "application/zip", "bundle-version"),
                                               ("plans/reports/123/1/manifest.json", manifest, "application/json", "manifest-version")):
                checksum = base64.b64encode(bytes.fromhex(rm.sha256(body))).decode()
                request = dict(Bucket=receipt["bucket"], Key=key, Body=body, ContentType=content,
                               ServerSideEncryption="aws:kms", SSEKMSKeyId=TARGET["artifacts"]["kms_key_id"],
                               BucketKeyEnabled=True, ChecksumSHA256=checksum)
                response = dict(VersionId=version, ServerSideEncryption="aws:kms", SSEKMSKeyId=TARGET["artifacts"]["kms_key_id"],
                                BucketKeyEnabled=True, ChecksumSHA256=checksum, ResponseMetadata={"HTTPStatusCode":200,"RetryAttempts":0})
                stub.add_response("put_object", response, request)
            result = self.publish(s3)
            stub.assert_no_pending_responses()
        self.assertEqual(result["bundle"], receipt)
        self.assertEqual(result["manifest"]["version_id"], "manifest-version")
        self.assertEqual(result["manifest"]["sha256"], rm.sha256(manifest))
        self.assertEqual(result["status"], "CANDIDATE")
        self.assertFalse(result["execution_allowed"])
        self.assertNotIn("inputs", result)

    def test_ambiguous_or_unversioned_upload_does_not_publish_manifest(self):
        self.stage()
        for response in ({"ResponseMetadata":{"HTTPStatusCode":200,"RetryAttempts":1}},
                         {"ResponseMetadata":{"HTTPStatusCode":200,"RetryAttempts":0},"VersionId":"null"}):
            s3 = Mock()
            s3.put_object.return_value = response
            with self.subTest(response=response), self.assertRaises(rm.ManifestError):
                self.publish(s3)
            self.assertEqual(s3.put_object.call_count, 1)
        s3 = Mock()
        s3.put_object.side_effect = TimeoutError("ambiguous")
        with self.assertRaises(TimeoutError):
            self.publish(s3)
        self.assertEqual(s3.put_object.call_count, 1)

    def test_bundle_or_input_substitution_fails_before_any_upload(self):
        self.stage()
        s3 = Mock()
        (self.work / "plan.zip").write_bytes(b"substituted")
        with self.assertRaises(rm.ManifestError):
            self.publish(s3)
        s3.put_object.assert_not_called()
        (self.root / runner.INPUT_SOURCE).write_bytes(b'{"jobs":{}}')
        with self.assertRaisesRegex(rm.ManifestError, "PREPARED_CONTEXT_CHANGED"):
            self.publish(s3)
        s3.put_object.assert_not_called()

    def test_job_output_injection_is_rejected(self):
        path = self.directory / "output"
        env = {"GITHUB_OUTPUT": str(path)}
        with self.assertRaises(rm.ManifestError):
            runner.emit("result", "x\nAWS_ACCESS_KEY_ID=bad", env)
        self.assertFalse(path.exists())
        runner.emit("result", {"value": "x\ny"}, env)
        self.assertEqual(len(path.read_text().splitlines()), 1)

    def test_sdk_session_uses_explicit_credentials_and_one_attempt(self):
        import boto3
        session = Mock()
        session.client.return_value.get_caller_identity.return_value = {
            "Account": "123456789012", "Arn": "arn:aws:sts::123456789012:assumed-role/application-plan/session"}
        with patch.object(boto3, "Session", return_value=session) as factory:
            client = runner.aws_session(self.env, "us-east-1", TARGET["execution"]["plan_role_arn"])
            client("s3")
            factory.assert_called_once_with(aws_access_key_id="dummy", aws_secret_access_key="dummy",
                                            aws_session_token="dummy", region_name="us-east-1")
            config = session.client.call_args.kwargs["config"]
            self.assertEqual(config.retries["total_max_attempts"], 1)
            self.assertTrue(config.ignore_configured_endpoint_urls)
        with patch.object(boto3, "Session") as factory, self.assertRaises(rm.ManifestError):
            runner.aws_session(dict(self.env, AWS_SESSION_TOKEN=""), "us-east-1", TARGET["execution"]["plan_role_arn"])
        factory.assert_not_called()

    def test_cli_does_not_print_sdk_error_contents(self):
        output = StringIO()
        with patch.object(sys, "argv", ["application_release_plan.py", "status"]), \
             patch.object(runner, "load_selected", return_value=(self.selected, EXECUTION)), \
             patch.object(runner, "aws_session", side_effect=RuntimeError("secret-sdk-payload")), \
             patch("sys.stderr", output):
            self.assertEqual(runner.main(), 1)
        self.assertNotIn("secret-sdk-payload", output.getvalue())
        self.assertIn("no approval or execution authority", output.getvalue())

    def test_helper_rejects_relative_or_symlinked_explicit_input_file(self):
        path = self.directory / "link.json"
        path.symlink_to(self.root / runner.INPUT_SOURCE)
        for value in ("relative.json", str(path)):
            process = subprocess.run(["bash", str(ROOT / "scripts/deployment/terraform-plan-artifact.sh"),
                                      "create", "--mode", "apply", "--working-directory", str(self.root),
                                      "--artifact-directory", str(self.work), "--artifact-basename", "application",
                                      "--context-json", "{}", "--var-file", value],
                                     env=dict(os.environ, **self.env), capture_output=True, text=True)
            self.assertNotEqual(process.returncode, 0)
            self.assertIn("--var-file requires a regular absolute file", process.stderr)

    def test_workflow_keeps_both_aws_jobs_disabled_and_resolve_without_oidc(self):
        workflow = (ROOT / ".github/workflows/application-release.yml").read_text()
        # Target the safety contract, not every YAML formatting choice. YAML syntax is checked separately.
        jobs = dict(re.findall(r"^  ([a-z][a-z-]*):\n(.*?)(?=^  [a-z][a-z-]*:|\Z)",
                               workflow.split("\njobs:\n", 1)[1], re.M | re.S))
        self.assertTrue({"resolve", "foundation-status", "plan"} <= set(jobs))
        self.assertNotIn("id-token:", jobs["resolve"])
        for job in ("foundation-status", "plan"):
            self.assertRegex(jobs[job], r"(?m)^    if: \$\{\{ false \}\}$")
        self.assertNotIn("upload-artifact@", jobs["plan"])
        self.assertNotIn("terraform apply", workflow)
        self.assertEqual(sum(jobs[job].count("role-chaining: false") for job in ("foundation-status", "plan")), 3)
        self.assertIn("inline-session-policy:", jobs["foundation-status"])
        self.assertNotIn("path: application", jobs["foundation-status"])
        self.assertLess(jobs["plan"].index("Revoke application read token before Terraform"), jobs["plan"].index("Obtain application Plan credentials"))
        self.assertLess(jobs["plan"].index("Clear Plan credentials before publication"), jobs["plan"].index("Obtain artifact upload credentials"))
        self.assertEqual(json.loads((ROOT / ".github/application-release/targets.json").read_text())["targets"], {})
        self.assertEqual(json.loads((ROOT / ".github/application-release/coordinators.json").read_text()), {})


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Offline approved-plan integration: GitHub fixtures, SDK stubs and fake Terraform."""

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

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/deployment"))
import application_release_apply as runner
import application_release_plan as plan
import release_coordinator as rc
import release_manifest as rm

spec = importlib.util.spec_from_file_location("plan_fixtures", ROOT / "scripts/tests/test-application-release-plan.py")
fixtures = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixtures)
TARGET, EXECUTION = fixtures.TARGET, fixtures.EXECUTION


class GitHub:
    def __init__(self):
        self.run = {"id": 123, "run_attempt": 1, "event": "workflow_dispatch", "head_sha": EXECUTION["commit_sha"],
                    "head_branch": "main", "path": ".github/workflows/application-release.yml",
                    "repository": {"full_name": EXECUTION["repository"]}, "head_repository": {"full_name": EXECUTION["repository"]},
                    "actor": {"login": EXECUTION["actor"]}, "triggering_actor": {"login": EXECUTION["triggering_actor"]}}
        self.jobs = [{"id": i, "run_id": 123, "head_sha": EXECUTION["commit_sha"], "name": name,
                      "status": "completed", "conclusion": "success"} for i, name in enumerate(runner.JOB_NAMES.values(), 10)]
        self.environment = {"id": 80, "name": TARGET["execution"]["apply_environment"], "can_admins_bypass": False,
                            "deployment_branch_policy": {"protected_branches": True, "custom_branch_policies": False},
                            "protection_rules": [{"type": "required_reviewers", "prevent_self_review": True,
                                                  "reviewers": [{"type": "User", "reviewer": {"id": 55}}]}]}
        self.reviews = [{"state": "approved", "environments": [{"id": 80, "name": self.environment["name"]}],
                         "user": {"id": 55, "login": "synthetic-reviewer", "type": "User"}}]
        self.artifacts = {str(i): {"id": i, "name": f"application-{kind}-123-1", "expired": False,
                                   "workflow_run": {"id": 123, "head_sha": EXECUTION["commit_sha"]}}
                          for i, kind in ((70, "approval"), (71, "outcome"))}
        self.calls = []

    def job(self, stage):
        return next(job for job in self.jobs if job["name"] == runner.JOB_NAMES[stage])

    def __call__(self, path, token):
        self.calls.append(path)
        if path.endswith("/approvals"):
            return rc.canonical(self.reviews)
        if "/environments/" in path:
            return rc.canonical(self.environment)
        if "/actions/artifacts/" in path:
            return rc.canonical(self.artifacts[path.rsplit("/", 1)[1]])
        if path.endswith("/jobs?per_page=100"):
            return rc.canonical({"total_count": len(self.jobs), "jobs": self.jobs})
        if path.endswith("/actions/runs/123"):
            return rc.canonical(self.run)
        raise AssertionError(path)


class ObjectStore:
    def __init__(self, handoff, manifest, bundle):
        self.objects = {handoff["manifest"]["key"]: (handoff["manifest"]["version_id"], manifest),
                        handoff["bundle"]["key"]: (handoff["bundle"]["version_id"], bundle)}
        self.requests = []
        self.overrides = {}

    def get_object(self, **request):
        self.requests.append(request)
        version, body = self.objects[request["Key"]]
        assert request == {"Bucket": TARGET["artifacts"]["bucket"], "Key": request["Key"], "VersionId": version, "ChecksumMode": "ENABLED"}
        return {"VersionId": version, "ContentLength": len(body), "Body": BytesIO(body), "ServerSideEncryption": "aws:kms",
                "SSEKMSKeyId": TARGET["artifacts"]["kms_key_id"], "BucketKeyEnabled": True,
                "ChecksumSHA256": base64.b64encode(bytes.fromhex(rm.sha256(body))).decode(), **self.overrides}


class ApplyTests(unittest.TestCase):
    def setUp(self):
        self.selected = plan.select_target(fixtures.REGISTRY, fixtures.COORDINATORS, "reports-dev", "refs/heads/main", EXECUTION)
        self.source = deepcopy(fixtures.fixtures.SOURCE)
        self.status = fixtures.fixtures.status(TARGET)
        raw = rc.canonical({"schema_version": 1, "account_id": TARGET["account_id"], "region": TARGET["region"],
                            "environment": TARGET["environment"], "foundation_revision": "f" * 40})
        self.status["publication"].update(raw_value_sha256=rm.sha256(raw), terraform_value_sha256=rm.sha256(raw))
        self.publication = {"Name": self.status["publication"]["name"], "ARN": self.status["publication"]["arn"],
                            "Version": 7, "Type": "String", "Value": raw.decode()}
        self.prepared = rm.prepare_plan(self.selected["resolved"], source=self.source, execution=EXECUTION,
                                        coordinator_status=self.status, application_inputs=fixtures.fixtures.INPUTS,
                                        lockfile=fixtures.fixtures.LOCKFILE, terraform_version=TARGET["terraform_version"])
        self.bundle = fixtures.fixtures.package(fixtures.fixtures.files_for(self.prepared))
        receipt = {"bucket": TARGET["artifacts"]["bucket"], "key": "plans/reports/123/1/plan.zip", "version_id": "bundle-version"}
        self.manifest = rm.build_manifest(self.prepared, self.bundle, receipt)
        self.handoff = {"schema_version": 1, "status": "CANDIDATE", "execution_allowed": False,
                        "target_id": "reports-dev", "source_revision": self.source["revision"], "executor": rm.executor_binding(self.prepared),
                        "bundle": receipt, "manifest": {"bucket": receipt["bucket"], "key": "plans/reports/123/1/manifest.json",
                                                         "version_id": "manifest-version", "sha256": rm.sha256(self.manifest)}}
        self.github = GitHub()
        self.s3 = ObjectStore(self.handoff, self.manifest, self.bundle)
        self.record = {"pk": "ENVIRONMENT", "schema_version": 1, "scope": rm.scope(TARGET), "revision": 10,
                       "eligibility": "ELIGIBLE", "eligibility_epoch": 4, "publication": self.status["publication"],
                       "active_operation_id": None, "updated_at": "synthetic"}
        self.store = rc.MemoryStore([self.record])
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.checkout = self.directory / "application"
        self.root = self.checkout / self.source["root"]
        self.root.mkdir(parents=True)
        (self.root / plan.INPUT_SOURCE).write_bytes(fixtures.fixtures.INPUTS)
        (self.root / rm.LOCK_FILE).write_bytes(fixtures.fixtures.LOCKFILE)
        self.work = self.directory / "work"
        self.work.mkdir()
        (self.work / "manifest.json").write_bytes(self.manifest)
        (self.work / "plan.zip").write_bytes(self.bundle)
        self.env = {value: str(EXECUTION[key]) for key, value in plan.IDENTITY_KEYS.items()}
        self.env.update({"GITHUB_RUN_ATTEMPT": "1", "GITHUB_JOB": "apply", "GITHUB_EVENT_NAME": "workflow_dispatch",
                         "RELEASE_REF_PROTECTED": "true", "PATH": os.environ["PATH"], "HOME": str(self.directory),
                         "AWS_ACCESS_KEY_ID": "dummy", "AWS_SECRET_ACCESS_KEY": "dummy", "AWS_SESSION_TOKEN": "dummy",
                         "TF_VAR_unapproved": "secret", "RELEASE_GITHUB_TOKEN": "github-secret", "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "oidc-secret"})
        self.commands = []
        self.apply_exit = 0
        self.interrupt = False
        self.plan_state = "DISABLED"
        self.result_state = "DISABLED"
        self.backend_override = {}
        self.version = TARGET["terraform_version"]
        self.head = patch.object(plan, "git_head", return_value=self.source["revision"])
        self.head.start()
        self.addCleanup(self.head.stop)
        self.clean = patch.object(plan, "git_clean", return_value=True)
        self.clean.start()
        self.addCleanup(self.clean.stop)

    def execution(self, stage):
        return dict(EXECUTION, job=stage)

    def approval(self):
        snapshot = runner.approval_snapshot(self.selected, self.source, self.execution("approval"), self.handoff, "token", fetch=self.github)
        reference = runner.evidence_reference(EXECUTION, "approval", snapshot, "70", "token", self.github)
        return {"snapshot": snapshot, "artifact_id": "70", "reference": reference}

    def verified(self):
        approval = runner.verified_approval(self.selected, self.source, self.execution("admit"), self.handoff,
                                             self.approval(), "token", self.github)
        verified, _, _ = runner.verify_candidate(self.prepared, self.handoff, approval, self.execution("admit"), self.s3)
        return approval, verified

    def claim(self):
        approval, verified = self.verified()
        grant = runner.admit(self.prepared, verified, self.execution("admit"), self.store, lambda _: self.publication)
        return approval, grant

    def fake_terraform(self, argv, **kwargs):
        self.commands.append(argv)
        for key in ("TF_VAR_unapproved", "RELEASE_GITHUB_TOKEN", "ACTIONS_ID_TOKEN_REQUEST_TOKEN"):
            self.assertNotIn(key, kwargs["env"])
        command = argv[2]
        if command == "init":
            (self.root / ".terraform").mkdir()
            backend = dict(self.prepared["backend"], **self.backend_override)
            (self.root / ".terraform/terraform.tfstate").write_bytes(rc.canonical({"backend": {"type": "s3", "config": backend}}))
        elif command == "version":
            kwargs["stdout"].write(rc.canonical({"terraform_version": self.version}))
        elif command == "show":
            resource = {"type": "aws_scheduler_schedule", "values": {"state": self.plan_state if len(argv) == 5 else self.result_state}}
            if len(argv) == 5:
                value = {"planned_values": {"root_module": {"resources": [resource]}}}
            else:
                publication = deepcopy(self.prepared["foundation"]["publication"])
                value = {"values": {"root_module": {"resources": [resource]}, "outputs": {
                    "name_prefix": {"value": "unit-dev-reports"}, "foundation_publication": {"value": publication},
                    "scheduler": {"value": {"schedules": {"nightly": {"state": self.result_state}}}}}}}
            kwargs["stdout"].write(rc.canonical(value))
        elif command == "apply":
            if self.interrupt:
                raise TimeoutError("private-diagnostic")
            if self.apply_exit:
                raise subprocess.CalledProcessError(self.apply_exit, argv)
        else:
            raise AssertionError(argv)
        return subprocess.CompletedProcess(argv, 0)

    def apply(self, approval, grant):
        return runner.run_apply(self.selected, self.source, self.status, self.execution("apply"), self.checkout, self.work,
                                grant, approval, self.handoff, self.env, self.fake_terraform)

    def finish(self, grant, packet=None):
        reported = None if packet is None else {"snapshot": packet, "artifact_id": "71",
            "reference": runner.evidence_reference(EXECUTION, "outcome", packet, "71", "token", self.github)}
        return runner.outcome(self.selected, self.execution("outcome"), grant, reported, "token", self.store, self.github)

    def test_full_approved_saved_plan_execution_releases_only_after_acceptance(self):
        approval, grant = self.claim()
        self.assertTrue(grant["claim"]["execution_allowed"])
        self.assertEqual(len(self.s3.requests), 2)
        packet = self.apply(approval, grant)
        self.assertEqual(packet["acceptance"], "PASSED")
        self.assertEqual(packet["terraform_exit_code"], 0)
        applies = [cmd for cmd in self.commands if cmd[2] == "apply"]
        self.assertEqual(applies, [["terraform", f"-chdir={self.root}", "apply", "-input=false", "-no-color", str(self.work / rm.PLAN_FILE)]])
        self.assertNotIn("plan", [cmd[2] for cmd in self.commands])
        result = self.finish(grant, packet)
        self.assertEqual(result["state"], "COMPLETED")
        self.assertIsNone(self.store.read(["ENVIRONMENT"])[0]["active_operation_id"])

    def test_every_entry_rejects_inherited_rerun_context(self):
        with self.assertRaisesRegex(rm.ManifestError, "FRESH_DISPATCH_REQUIRED"):
            plan.identity(dict(self.env, GITHUB_RUN_ATTEMPT="2"))
        for stage in ("approval", "admit", "apply", "outcome"):
            with self.subTest(stage=stage), self.assertRaises(rm.ManifestError):
                runner.require_stage(dict(self.execution(stage), run_attempt=2), stage)
        self.github.run["run_attempt"] = 2
        with self.assertRaises(rm.ManifestError):
            self.approval()

    def test_github_execution_and_upstream_job_substitution_are_rejected(self):
        for key, value in (("head_sha", "9" * 40), ("event", "pull_request"), ("path", ".github/workflows/other.yml")):
            with self.subTest(key=key):
                self.github = GitHub()
                self.github.run[key] = value
                with self.assertRaises(rm.ManifestError):
                    self.approval()
        self.github = GitHub()
        self.github.job("plan")["conclusion"] = "failure"
        with self.assertRaises(rm.ManifestError):
            self.approval()
        self.github = GitHub()
        self.github.jobs.append(deepcopy(self.github.job("approval")))
        with self.assertRaises(rm.ManifestError):
            self.approval()

    def test_review_requires_expected_protected_environment_and_human_approval(self):
        changes = (lambda g: g.environment.update(can_admins_bypass=True),
                   lambda g: g.environment.update(protection_rules=[]),
                   lambda g: g.environment.update(deployment_branch_policy=None),
                   lambda g: g.environment.update(deployment_branch_policy={"protected_branches": False, "custom_branch_policies": False}),
                   lambda g: g.reviews.clear(), lambda g: g.reviews[0].update(state="rejected"),
                   lambda g: g.reviews[0]["environments"][0].update(id=999),
                   lambda g: g.reviews[0]["user"].update(type="Bot"),
                   lambda g: g.reviews[0]["user"].update(login=EXECUTION["actor"]))
        for change in changes:
            self.github = GitHub()
            change(self.github)
            with self.subTest(change=change), self.assertRaises(rm.ManifestError):
                self.approval()

    def test_approval_snapshot_and_evidence_artifact_are_not_caller_authority(self):
        for field in ("manifest_sha256", "reviewer"):
            approval = self.approval()
            approval["snapshot"][field] = "9" * 64 if field == "manifest_sha256" else {"id": 999, "login": "attacker"}
            with self.subTest(field=field), self.assertRaises(rm.ManifestError):
                runner.verified_approval(self.selected, self.source, self.execution("admit"), self.handoff, approval, "token", self.github)
        for change in ({"expired": True}, {"name": "application-approval-123-2"}, {"workflow_run": {"id": 999, "head_sha": EXECUTION["commit_sha"]}}):
            self.github = GitHub()
            approval = self.approval()
            self.github.artifacts["70"].update(change)
            with self.subTest(change=change), self.assertRaises(rm.ManifestError):
                runner.verified_approval(self.selected, self.source, self.execution("admit"), self.handoff, approval, "token", self.github)

    def test_candidate_cannot_select_another_target_attempt_or_latest_object(self):
        original = deepcopy(self.handoff)
        changes = (lambda h: h.update(target_id="other"), lambda h: h["executor"].update(job="other"),
                   lambda h: h["bundle"].update(version_id="null"), lambda h: h["bundle"].update(key="plans/reports/123/2/plan.zip"),
                   lambda h: h["manifest"].update(bucket="attacker"))
        for change in changes:
            value = deepcopy(original)
            change(value)
            with self.subTest(change=change), self.assertRaises(rm.ManifestError):
                runner.candidate(self.selected, self.source, EXECUTION, value)

    def test_exact_download_rejects_version_checksum_key_and_bucket_key_changes(self):
        for change in ({"VersionId": "other"}, {"ChecksumSHA256": "wrong"}, {"SSEKMSKeyId": "other"}, {"BucketKeyEnabled": False}):
            self.s3.overrides = change
            with self.subTest(change=change), self.assertRaises(rm.ManifestError):
                runner.download(self.s3, self.handoff["bundle"], TARGET["artifacts"])

    def test_real_sdk_get_object_uses_version_and_checksum_mode(self):
        import boto3
        from botocore.config import Config
        from botocore.stub import Stubber
        s3 = boto3.client("s3", region_name="us-east-1", aws_access_key_id="dummy", aws_secret_access_key="dummy",
                          aws_session_token="dummy", config=Config(retries={"total_max_attempts": 1}))
        request = dict(Bucket=TARGET["artifacts"]["bucket"], Key=self.handoff["bundle"]["key"], VersionId="bundle-version", ChecksumMode="ENABLED")
        response = self.s3.get_object(**request)
        with Stubber(s3) as stub:
            stub.add_response("get_object", response, request)
            self.assertEqual(runner.download(s3, self.handoff["bundle"], TARGET["artifacts"]), self.bundle)
            stub.assert_no_pending_responses()

    def test_source_context_uses_exact_git_objects_and_rejects_symlinks(self):
        prefix = "repos/example/application/git/"
        files = {plan.INPUT_SOURCE: fixtures.fixtures.INPUTS, rm.LOCK_FILE: fixtures.fixtures.LOCKFILE}
        values = {prefix + "commits/" + self.source["revision"]: {"sha": self.source["revision"], "tree": {"sha": "root"}},
                  prefix + "trees/root": {"sha": "root", "truncated": False, "tree": [{"path": "infra", "type": "tree", "mode": "040000", "sha": "infra"}]},
                  prefix + "trees/infra": {"sha": "infra", "truncated": False, "tree": [{"path": "jobs", "type": "tree", "mode": "040000", "sha": "jobs"}]},
                  prefix + "trees/jobs": {"sha": "jobs", "truncated": False, "tree": []}}
        for index, (name, body) in enumerate(files.items()):
            sha = str(index) * 40
            values[prefix + "trees/jobs"]["tree"].append({"path": name, "type": "blob", "mode": "100644", "sha": sha})
            values[prefix + "blobs/" + sha] = {"sha": sha, "encoding": "base64", "content": base64.b64encode(body).decode(), "size": len(body)}
        fetch = lambda path, token: rc.canonical(values[path])
        self.assertEqual(runner.prepare_context(self.selected, self.source, self.status, self.execution("admit"), "token", fetch), self.prepared)
        values[prefix + "trees/jobs"]["tree"][0]["mode"] = "120000"
        with self.assertRaises(rm.ManifestError):
            runner.prepare_context(self.selected, self.source, self.status, self.execution("admit"), "token", fetch)

    def test_changed_input_and_changed_foundation_never_authorize_claim(self):
        approval, verified = self.verified()
        changed = deepcopy(self.prepared)
        changed["inputs"]["jobs"] = {}
        with self.assertRaises(rm.ManifestError):
            runner.verify_candidate(changed, self.handoff, approval, self.execution("admit"), self.s3)
        self.publication["Version"] = 8
        with self.assertRaisesRegex(rm.ManifestError, "FRESH_EXECUTION_CLAIM_REQUIRED"):
            runner.admit(self.prepared, verified, self.execution("admit"), self.store, lambda _: self.publication)
        identifier = rc.operation_id(verified["binding"])
        self.assertEqual(self.store.read(["OPERATION#" + identifier])[0]["state"], "RESERVED")

    def test_lost_claim_acknowledgement_keeps_ownership_without_reconstructing_grant(self):
        _, verified = self.verified()
        original = self.store.commit
        def commit(before, after):
            original(before, after)
            if after[1]["state"] == "EXECUTION_CLAIMED":
                raise rc.StoreUncertain("acknowledgement lost")
        self.store.commit = commit
        with self.assertRaisesRegex(rm.ManifestError, "FRESH_EXECUTION_CLAIM_REQUIRED"):
            runner.admit(self.prepared, verified, self.execution("admit"), self.store, lambda _: self.publication)
        identifier = rc.operation_id(verified["binding"])
        self.assertEqual(self.store.read(["OPERATION#" + identifier])[0]["state"], "EXECUTION_CLAIMED")
        with self.assertRaisesRegex(rm.ManifestError, "RESERVATION_NOT_ACKNOWLEDGED"):
            runner.admit(self.prepared, verified, self.execution("admit"), self.store, lambda _: self.publication)
        self.assertEqual(self.store.read(["ENVIRONMENT"])[0]["active_operation_id"], identifier)

    def test_changed_grant_or_local_plan_is_rejected_before_terraform(self):
        approval, grant = self.claim()
        bad = deepcopy(grant)
        bad["claim"]["execution_allowed"] = False
        with self.assertRaises(rm.ManifestError):
            self.apply(approval, bad)
        (self.work / "manifest.json").write_bytes(b"{}")
        with self.assertRaises(rm.ManifestError):
            self.apply(approval, grant)
        self.assertEqual(self.commands, [])

    def test_backend_override_prevents_apply_and_retains_claim(self):
        approval, grant = self.claim()
        self.backend_override = {"key": "foundation.tfstate"}
        packet = self.apply(approval, grant)
        self.assertEqual(packet["execution_status"], "UNKNOWN")
        self.assertFalse(any(cmd[2] == "apply" for cmd in self.commands))
        self.assertEqual(self.finish(grant, packet)["state"], "RECOVERY_REQUIRED")

    def test_toolchain_change_prevents_apply(self):
        approval, grant = self.claim()
        self.version = "0.0.0"
        packet = self.apply(approval, grant)
        self.assertEqual(packet["execution_status"], "UNKNOWN")
        self.assertFalse(any(cmd[2] == "apply" for cmd in self.commands))

    def test_plan_that_enables_delivery_is_not_executed(self):
        approval, grant = self.claim()
        self.plan_state = "ENABLED"
        self.apply(approval, grant)
        self.assertFalse(any(cmd[2] == "apply" for cmd in self.commands))

    def test_verified_promotion_cannot_fall_through_to_ordinary_apply(self):
        approval, grant = self.claim()
        # Isolate the execution decision after broker and plan verification.
        with patch.dict(self.selected["resolved"]["configuration"], broker_artifact={}), \
                patch.object(plan, "prepare", return_value=(self.root, self.prepared)), \
                patch.object(plan, "aws_session"), patch("broker_artifact.fetch_promoted"), \
                patch("broker_artifact.check_deployment", return_value=object()) as verify:
            packet = self.apply(approval, grant)
        verify.assert_called_once()
        self.assertFalse(any(cmd[2] == "apply" for cmd in self.commands))
        self.assertEqual(self.finish(grant, packet)["state"], "RECOVERY_REQUIRED")

    def test_disabled_posture_checks_cover_each_delivery_path(self):
        for kind, bad, good in (("aws_scheduler_schedule", {"state": "ENABLED"}, {"state": "DISABLED"}),
                                ("aws_cloudwatch_event_rule", {"state": "ENABLED"}, {"state": "DISABLED"}),
                                ("aws_lambda_event_source_mapping", {"enabled": True}, {"enabled": False}),
                                ("aws_lambda_function", {"reserved_concurrent_executions": -1}, {"reserved_concurrent_executions": 0})):
            with self.subTest(kind=kind):
                runner.disabled_resources([{"type": kind, "values": good}])
                with self.assertRaises(rm.ManifestError):
                    runner.disabled_resources([{"type": kind, "values": bad}])

    def test_nonzero_apply_is_not_retried_and_requires_recovery(self):
        approval, grant = self.claim()
        self.apply_exit = 1
        packet = self.apply(approval, grant)
        self.assertEqual(packet["terraform_exit_code"], 1)
        self.assertEqual(sum(cmd[2] == "apply" for cmd in self.commands), 1)
        self.github.job("apply")["conclusion"] = "failure"
        self.assertEqual(self.finish(grant, packet)["state"], "RECOVERY_REQUIRED")
        operation = self.store.read(["OPERATION#" + grant["claim"]["operation_id"]])[0]
        self.assertEqual(operation["evidence"]["terraform_exit_code"], 1)

    def test_successful_apply_with_failed_acceptance_keeps_ownership(self):
        approval, grant = self.claim()
        self.result_state = "ENABLED"
        packet = self.apply(approval, grant)
        self.assertEqual(packet["terraform_exit_code"], 0)
        self.assertEqual(packet["acceptance"], "FAILED")
        self.assertEqual(self.finish(grant, packet)["state"], "RECOVERY_REQUIRED")

    def test_interrupted_apply_keeps_ownership(self):
        approval, grant = self.claim()
        self.interrupt = True
        packet = self.apply(approval, grant)
        self.assertEqual(packet["execution_status"], "UNKNOWN")
        self.assertEqual(self.finish(grant, packet)["state"], "RECOVERY_REQUIRED")

    def test_missing_result_is_unknown_even_when_github_job_is_green(self):
        _, grant = self.claim()
        self.assertEqual(self.finish(grant)["state"], "RECOVERY_REQUIRED")

    def test_cancellation_cannot_be_overridden_by_a_success_packet(self):
        _, grant = self.claim()
        packet = runner.result_packet(grant, self.execution("apply"), "COMPLETED", 0, "PASSED")
        self.github.job("apply")["conclusion"] = "cancelled"
        self.assertEqual(self.finish(grant, packet)["state"], "RECOVERY_REQUIRED")

    def test_wrong_claim_result_never_releases_environment(self):
        _, grant = self.claim()
        packet = runner.result_packet(grant, self.execution("apply"), "COMPLETED", 0, "PASSED")
        packet["execution_claim_id"] = "other"
        with self.assertRaises(rm.ManifestError):
            self.finish(grant, packet)
        self.assertIsNotNone(self.store.read(["ENVIRONMENT"])[0]["active_operation_id"])

    def test_cli_sanitizes_errors_and_rejects_wrong_job(self):
        for command in ("approve", "prepare-context", "admit", "download", "apply", "seal-approval", "seal-outcome", "check-outcome", "outcome"):
            output = StringIO()
            with self.subTest(command=command), patch.object(sys, "argv", ["runner", command]), \
                 patch.object(plan, "load_selected", return_value=(self.selected, dict(EXECUTION, job="unapproved"))), \
                 patch("sys.stderr", output), patch.object(plan, "aws_session") as session:
                self.assertEqual(runner.main(), 1)
                session.assert_not_called()
                self.assertNotIn("unapproved", output.getvalue())

    def test_cli_admission_wires_only_coordinator_credentials_and_emits_fresh_grant(self):
        self.selected["job_targets"] = []  # Ownership fixture; live scopes are covered by job-release tests.
        work = self.directory / "application-apply-123-1"
        work.mkdir()
        (work / "prepared.json").write_bytes(rc.canonical(self.prepared))
        output = self.directory / "github-output"
        env = {**self.env, "GITHUB_JOB": "admit", "RUNNER_TEMP": str(self.directory), "GITHUB_OUTPUT": str(output),
               "RELEASE_SOURCE": rc.canonical(self.source).decode(), "RELEASE_STATUS": rc.canonical(self.status).decode(),
               "RELEASE_CANDIDATE": rc.canonical(self.handoff).decode(), "RELEASE_APPROVAL": rc.canonical(self.approval()).decode()}
        approved = runner.verified_approval
        ssm = Mock()
        ssm.get_parameter.return_value = {"Parameter": self.publication}
        client = lambda service: self.s3 if service == "s3" else ssm
        memory = self.store
        class SyntheticStore:
            def __init__(self, client, table_arn):
                self.table_arn = table_arn
                self.read, self.commit = memory.read, memory.commit
        with patch.dict(os.environ, env, clear=True), patch.object(sys, "argv", ["runner", "admit"]), \
             patch.object(plan, "load_selected", return_value=(self.selected, self.execution("admit"))), \
             patch.object(plan, "aws_session", return_value=client) as session, \
             patch.object(rc, "DynamoStore", SyntheticStore), \
             patch.object(runner, "verified_approval", side_effect=lambda *args: approved(*args, fetch=self.github)):
            self.assertEqual(runner.main(), 0)
        self.assertEqual(session.call_args.args[2], TARGET["coordination"]["coordinator_role_arn"])
        ssm.get_parameter.assert_called_once_with(Name=TARGET["coordination"]["parameter_name"], WithDecryption=False)
        grant = json.loads(output.read_text().removeprefix("grant="))
        self.assertEqual(grant["claim"]["status"], "EXECUTION_GRANTED")
        runner.check_grant(grant, self.execution("apply"))

    def test_workflow_preserves_disabled_jobs_and_authority_separation(self):
        workflow = (ROOT / ".github/workflows/application-release.yml").read_text()
        jobs = dict(re.findall(r"^  ([a-z][a-z-]*):\n(.*?)(?=^  [a-z][a-z-]*:|\Z)", workflow.split("\njobs:\n", 1)[1], re.M | re.S))
        self.assertEqual(set(jobs), {"resolve", "foundation-status", "plan", "approval", "admit", "apply", "outcome"})
        for job in ("foundation-status", "plan", "approval", "admit", "apply"):
            self.assertRegex(jobs[job], r"(?m)^    if: \$\{\{ false \}\}$")
        self.assertIn("if: ${{ always() && false && needs.admit.result == 'success' }}", jobs["outcome"])
        self.assertNotIn("id-token:", jobs["approval"])
        self.assertNotIn("configure-aws-credentials", jobs["approval"])
        for job in ("admit", "outcome"):
            self.assertNotIn("path: application", jobs[job])
            self.assertNotIn("execution.apply_role_arn", jobs[job])
        self.assertNotIn("coordinator_role_arn", jobs["apply"])
        self.assertIn("artifacts.download_role_arn", jobs["apply"])
        self.assertNotIn("artifacts.upload_role_arn", jobs["apply"])
        self.assertNotIn("cancel-before-execution", workflow)
        self.assertLess(jobs["apply"].index("Revoke application read token"), jobs["apply"].index("Obtain download credentials"))
        self.assertLess(jobs["apply"].index("Download and verify"), jobs["apply"].index("Obtain apply credentials"))
        self.assertEqual(workflow.count("role-chaining: false"), 7)
        for value in re.findall(r"uses: (\S+)", workflow):
            self.assertRegex(value, r"@[0-9a-f]{40}$")
        self.assertIn("/approval.json", jobs["approval"])
        self.assertIn("/outcome.json", jobs["apply"])
        self.assertNotIn("/terraform.log", workflow)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Offline foundation coordination: synthetic GitHub, records, S3 and Terraform."""

import base64
from copy import deepcopy
import importlib.util
from io import BytesIO
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
from zipfile import ZipFile, ZIP_DEFLATED

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/deployment"))
import foundation_release as runner
import application_release_apply as apply
import application_release_plan as plan
import release_coordinator as rc
import release_manifest as rm

spec = importlib.util.spec_from_file_location("apply_fixtures", ROOT / "scripts/tests/test-application-release-apply.py")
fixtures = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixtures)
EXECUTION = dict(fixtures.EXECUTION, workflow_sha=fixtures.EXECUTION["commit_sha"], workflow_ref="example/platform/.github/workflows/foundation-release.yml@refs/heads/main")
TARGET = {k: deepcopy(v) for k, v in fixtures.TARGET.items()
          if k not in {"application_id", "runtime_permissions_boundary_arns", "allowed_modes"}}
TARGET.update(source={"repository": "example/platform", "root": "environments/dev", "allowed_refs": ["refs/heads/main"]},
              restore_validation_ca_sha256=None)
TARGET["backend"]["key"] = "baseline/dev.tfstate"
TARGET["execution"].update(workflow_ref=EXECUTION["workflow_ref"], plan_environment="dev-plan", apply_environment="dev")
TARGET["artifacts"]["key_prefix"] = "foundation-plans/"
REGISTRY = rc.canonical({"schema_version": 1, "targets": {"dev": TARGET}})
EMPTY = rc.canonical({"schema_version": 1, "targets": {}})
INPUTS = rc.canonical({"foundation_application_contract": {"ecr_repository_keys": ["reports"]}})
LOCKFILE = b'synthetic reviewed lockfile\n'


def package(files):
    output = BytesIO()
    with ZipFile(output, "w", compression=ZIP_DEFLATED) as archive:
        for name, value in files.items():
            archive.writestr(name, value)
    return output.getvalue()


def files_for(prepared):
    e = prepared["execution"]
    metadata = {"schema_version": 1, "plan_mode": "apply", "terraform_version": TARGET["terraform_version"],
                "github": {"commit_sha": e["commit_sha"], "repository": e["repository"], "workflow_run_id": e["run_id"],
                           "workflow_run_attempt": "1", "ref": e["ref"], "actor": e["actor"],
                           "triggering_actor": e["triggering_actor"], "workflow_ref": e["workflow_ref"]},
                "context": prepared["context"]}
    files = {rm.INPUT_FILE: rc.canonical(prepared["inputs"]), rm.LOCK_FILE: LOCKFILE,
             runner.PLAN_FILE: b'exact saved binary plan', runner.TEXT_FILE: b'private readable plan',
             runner.METADATA_FILE: rc.canonical(metadata),
             **{name: b'exact lambda package' for name in prepared["packages"]}}
    files[runner.CHECKSUM_FILE] = ''.join(f'{rm.sha256(files[name])}  {name}\n' for name in
                                        (runner.PLAN_FILE, runner.TEXT_FILE, runner.METADATA_FILE)).encode()
    return files


class FoundationTests(unittest.TestCase):
    def setUp(self):
        self.selected = runner.select_target(REGISTRY, fixtures.fixtures.COORDINATORS, "dev", EXECUTION)
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.checkout = Path(self.temp.name) / "platform"
        self.root = self.checkout / "environments/dev"
        self.root.mkdir(parents=True)
        (self.root / runner.INPUT_SOURCE).write_bytes(INPUTS)
        (self.root / rm.LOCK_FILE).write_bytes(LOCKFILE)
        for name in runner.AUTOMATION_PACKAGES + runner.RESTORE_PACKAGES:
            (self.checkout / name).parent.mkdir(parents=True, exist_ok=True)
        self.work = Path(self.temp.name) / "work"
        for function, result in (("git_head", EXECUTION["commit_sha"]), ("git_clean", True)):
            mock = patch.object(plan, function, return_value=result)
            mock.start(); self.addCleanup(mock.stop)
        self.prepared = runner.prepare(self.selected, EXECUTION, self.checkout)[1]
        self.files = files_for(self.prepared)
        self.bundle = package(self.files)
        self.receipt = {"bucket": TARGET["artifacts"]["bucket"], "key": "foundation-plans/123/1/plan.zip", "version_id": "bundle-version"}
        self.manifest = runner.manifest_for(self.prepared, self.bundle, self.receipt)
        self.handoff = {"schema_version": 1, "status": "CANDIDATE", "execution_allowed": False, "target_id": "dev",
                        "source_revision": EXECUTION["commit_sha"], "executor": apply.executor(EXECUTION), "bundle": self.receipt,
                        "manifest": {"bucket": self.receipt["bucket"], "key": "foundation-plans/123/1/manifest.json",
                                     "version_id": "manifest-version", "sha256": rm.sha256(self.manifest)}}
        self.github = fixtures.GitHub()
        self.github.run["path"] = ".github/workflows/foundation-release.yml"
        self.github.environment["name"] = "dev"
        self.github.reviews[0]["environments"][0]["name"] = "dev"
        for stage, job in zip(apply.JOB_NAMES, self.github.jobs):
            job["name"] = runner.JOB_NAMES[stage]
        for artifact in self.github.artifacts.values():
            artifact["name"] = artifact["name"].replace("application-", "foundation-")
        self.s3 = fixtures.ObjectStore(self.handoff, self.manifest, self.bundle)
        raw = rc.canonical({"schema_version": 1, "account_id": TARGET["account_id"], "region": TARGET["region"],
                            "environment": "dev", "foundation_revision": EXECUTION["commit_sha"]})
        self.publication = {"Name": TARGET["coordination"]["parameter_name"], "ARN": TARGET["coordination"]["parameter_arn"],
                            "Type": "String", "Version": 8, "Value": raw.decode()}
        self.record = {"pk": "ENVIRONMENT", "schema_version": 1, "scope": rm.scope(TARGET), "revision": 10,
                       "eligibility": "BLOCKED", "eligibility_epoch": 4, "publication": None,
                       "active_operation_id": None, "updated_at": "synthetic"}
        self.store = rc.MemoryStore([self.record])
        self.env = {key: str(EXECUTION[value]) for value, key in plan.IDENTITY_KEYS.items()}
        self.env.update(GITHUB_RUN_ATTEMPT="1", GITHUB_EVENT_NAME="workflow_dispatch", RELEASE_REF_PROTECTED="true",
                        PATH=os.environ["PATH"], HOME=str(self.checkout), AWS_ACCESS_KEY_ID="dummy", AWS_SECRET_ACCESS_KEY="dummy",
                        AWS_SESSION_TOKEN="dummy", TF_VAR_unapproved="secret", RELEASE_GITHUB_TOKEN="github-secret",
                        ACTIONS_ID_TOKEN_REQUEST_TOKEN="oidc-secret")
        self.commands = []
        self.apply_exit = 0
        self.retirement = False
        self.acceptance_fails = False
        self.interrupt = False
        self.backend_override = {}

    def execution(self, stage):
        return dict(EXECUTION, job=stage)

    def approval(self):
        snapshot = apply.approval_snapshot(self.selected, runner.source_for(self.selected, EXECUTION), self.execution("approval"),
                                           self.handoff, "token", fetch=self.github, job_names=runner.JOB_NAMES)
        reference = apply.evidence_reference(EXECUTION, "approval", snapshot, "70", "token", self.github, artifact_prefix="foundation")
        return {"snapshot": snapshot, "artifact_id": "70", "reference": reference}

    def verified(self):
        approval = runner.verified_approval(self.selected, self.execution("admit"), self.handoff, self.approval(), "token", self.github)
        verified, _, _ = runner.verify_candidate(self.prepared, self.handoff, approval, self.execution("admit"), self.s3)
        return approval, verified

    def claim(self):
        approval, verified = self.verified()
        grant = apply.admit(self.prepared, verified, self.execution("admit"), self.store, lambda _: self.publication)
        return approval, grant

    def observed(self):
        context = rc.TrustedContext(rm.scope(TARGET), TARGET["coordination"]["parameter_name"], frozenset())
        return rc.Coordinator(None, context, lambda _: self.publication)._current_publication()

    def document(self):
        current = self.observed()
        return {"outputs": {"lifecycle_protection": {"value": {"production_retirement_mode": self.retirement}},
                            "foundation_application_contract": {"value": {"schema_version": 1,
                               **{k: current[k] for k in ("name", "arn", "version")},
                               "value_sha256": current["terraform_value_sha256"]}}}, "root_module": {"resources": []}}

    def fake_terraform(self, argv, **kwargs):
        self.commands.append(argv)
        for secret in ("TF_VAR_unapproved", "RELEASE_GITHUB_TOKEN", "ACTIONS_ID_TOKEN_REQUEST_TOKEN"):
            self.assertNotIn(secret, kwargs["env"])
        if argv[0] == "bash":
            if "validate-ecs-release.sh" in argv[1]:
                if self.acceptance_fails:
                    raise subprocess.CalledProcessError(1, argv)
            else:
                for name, value in files_for(self.prepared).items():
                    destination = self.checkout / name if name in self.prepared["packages"] else self.work / name
                    if not destination.exists():
                        destination.write_bytes(value)
            return subprocess.CompletedProcess(argv, 0)
        command = argv[2]
        if command == "init":
            (self.root / ".terraform").mkdir()
            (self.root / ".terraform/terraform.tfstate").write_bytes(rc.canonical({"backend": {"type": "s3",
                "config": {**self.prepared["backend"], **self.backend_override}}}))
        elif command == "version":
            kwargs["stdout"].write(rc.canonical({"terraform_version": TARGET["terraform_version"]}))
        elif command == "show":
            name = "planned_values" if len(argv) == 5 else "values"
            kwargs["stdout"].write(rc.canonical({name: self.document()}))
        elif command == "apply":
            self.assertEqual(argv, ["terraform", f"-chdir={self.root}", "apply", "-input=false", "-no-color", str(self.work / runner.PLAN_FILE)])
            self.assertEqual((self.work / runner.PLAN_FILE).read_bytes(), self.files[runner.PLAN_FILE])
            for name in self.prepared["packages"]:
                self.assertEqual((self.checkout / name).read_bytes(), self.files[name])
            if self.interrupt:
                raise OSError("uncertain runner termination")
            if self.apply_exit:
                raise subprocess.CalledProcessError(self.apply_exit, argv)
        else:
            raise AssertionError(argv)
        return subprocess.CompletedProcess(argv, 0)

    def execute(self):
        approval, grant = self.claim()
        self.work.mkdir()
        (self.work / "plan.zip").write_bytes(self.bundle)
        (self.work / "manifest.json").write_bytes(self.manifest)
        result = runner.run_apply(self.selected, self.execution("apply"), self.checkout, self.work, grant, approval,
                                  self.handoff, self.env, lambda _: self.publication, self.fake_terraform)
        return grant, result

    def report(self, packet):
        reference = apply.evidence_reference(EXECUTION, "outcome", packet, "71", "token", self.github, artifact_prefix="foundation")
        return {"snapshot": packet, "artifact_id": "71", "reference": reference}

    def finish(self, grant, packet):
        return runner.outcome(self.selected, self.execution("outcome"), grant, self.report(packet) if packet else None,
                              "token", self.store, lambda _: self.publication, self.github)

    def test_application_and_foundation_must_share_coordination_scope(self):
        runner.verify_application_registration(self.selected, fixtures.fixtures.REGISTRY)
        runner.verify_application_registration(self.selected, EMPTY)
        for section, key, value in (("coordination", "table_arn", TARGET["coordination"]["table_arn"] + "-other"),
                                    ("artifacts", "bucket", "other-plans")):
            targets = rm.json_bytes(fixtures.fixtures.REGISTRY)
            targets["targets"]["reports-dev"][section][key] = value
            with self.subTest(section=section), self.assertRaises(rm.ManifestError):
                runner.verify_application_registration(self.selected, rc.canonical(targets))

    def test_lost_claim_acknowledgement_never_reconstructs_permission(self):
        commit = self.store.commit
        def uncertain(before, after):
            commit(before, after)
            if after[1]["state"] == "EXECUTION_CLAIMED":
                raise rc.StoreUncertain("lost acknowledgement")
        self.store.commit = uncertain
        with self.assertRaises(rm.ManifestError):
            self.claim()
        self.assertIsNotNone(self.store.read(["ENVIRONMENT"])[0]["active_operation_id"])
        with self.assertRaises(rm.ManifestError):
            self.claim()

    def test_job_delivery_checks_do_not_disable_foundation_automation(self):
        document = {"planned_values": self.document()}
        resources = document["planned_values"]["root_module"]["resources"]
        resources.append({"address": "module.baseline.module.automation.aws_lambda_function.isolation",
                          "type": "aws_lambda_function", "values": {"reserved_concurrent_executions": -1}})
        runner.normal_posture(document, planned=True)
        resources.append({"address": "module.application_jobs.module.broker.aws_lambda_event_source_mapping.requests",
                          "type": "aws_lambda_event_source_mapping", "values": {"enabled": True}})
        with self.assertRaises(rm.ManifestError):
            runner.normal_posture(document, planned=True)

    def test_retirement_candidate_is_rejected_before_publication(self):
        self.retirement = True
        with self.assertRaises(rm.ManifestError):
            runner.run_plan(self.selected, self.execution("plan"), self.checkout, self.work, self.env, self.fake_terraform)
        self.assertFalse((self.work / "plan.zip").exists())

    def test_target_binds_foundation_root_backend_and_separate_authority(self):
        mutations = [("source", "root", "bootstrap/dev/account"), ("source", "repository", "attacker/source"),
                     ("backend", "key", "application.tfstate"), ("backend", "workspace", "other"),
                     ("backend", "allowed_account_ids", ["999999999999"]), ("backend", "encrypt", False),
                     ("artifacts", "key_prefix", "plans/reports/"), ("artifacts", "bucket", TARGET["backend"]["bucket"]),
                     ("execution", "apply_role_arn", TARGET["coordination"]["coordinator_role_arn"])]
        for section, key, value in mutations:
            target = deepcopy(TARGET); target[section][key] = value
            with self.subTest(section=section, key=key), self.assertRaises((rm.ManifestError, KeyError)):
                runner.select_target(rc.canonical({"schema_version": 1, "targets": {"dev": target}}),
                                      fixtures.fixtures.COORDINATORS, "dev", EXECUTION)

    def test_fresh_protected_same_revision_dispatch_is_required(self):
        for change in ({"run_attempt": 2}, {"workflow_sha": "c" * 40}, {"ref": "refs/heads/feature"},
                       {"workflow_ref": EXECUTION["workflow_ref"].replace("foundation-release", "terraform-apply")}):
            with self.subTest(change=change), self.assertRaises(rm.ManifestError):
                runner.select_target(REGISTRY, fixtures.fixtures.COORDINATORS, "dev", dict(EXECUTION, **change))
        for change in ({"GITHUB_RUN_ATTEMPT": "2"}, {"RELEASE_REF_PROTECTED": "false"}):
            with self.subTest(change=change), self.assertRaises(rm.ManifestError):
                plan.identity(dict(self.env, **change))

    def test_inputs_inject_exact_revision_and_reject_retirement_or_identity_override(self):
        self.assertEqual(self.prepared["inputs"]["foundation_application_contract"]["foundation_revision"], EXECUTION["commit_sha"])
        self.assertIs(self.prepared["inputs"]["production_retirement_mode"], False)
        for key, value in (("production_retirement_mode", True), ("cloud_name", "other"), ("primary_region", "us-west-2"),
                           ("foundation_application_contract", {"foundation_revision": "f" * 40})):
            (self.root / runner.INPUT_SOURCE).write_bytes(rc.canonical({**rm.json_bytes(INPUTS), key: value}))
            with self.subTest(key=key), self.assertRaises(rm.ManifestError):
                runner.prepare(self.selected, EXECUTION, self.checkout)

    def test_ambient_inputs_and_symlink_roots_are_rejected(self):
        ambient = self.root / "danger.auto.tfvars.json"; ambient.write_text('{}')
        with self.assertRaises(rm.ManifestError):
            runner.prepare(self.selected, EXECUTION, self.checkout)
        ambient.unlink()
        source = self.root / runner.INPUT_SOURCE; source.unlink(); source.symlink_to(self.root / rm.LOCK_FILE)
        with self.assertRaises(rm.ManifestError):
            runner.prepare(self.selected, EXECUTION, self.checkout)

    def test_restore_packages_require_reviewed_ca_and_enter_bundle(self):
        (self.root / runner.INPUT_SOURCE).write_bytes(rc.canonical({**rm.json_bytes(INPUTS), "restore_validation_enabled": True}))
        with self.assertRaises(rm.ManifestError):
            runner.prepare(self.selected, EXECUTION, self.checkout)
        selected = deepcopy(self.selected); selected["resolved"]["configuration"]["restore_validation_ca_sha256"] = "c" * 64
        prepared = runner.prepare(selected, EXECUTION, self.checkout)[1]
        self.assertEqual(prepared["packages"], list(runner.AUTOMATION_PACKAGES + runner.RESTORE_PACKAGES))
        self.assertEqual(set(runner.bundle_files(package(files_for(prepared)), prepared)), runner.BASE_FILES | set(prepared["packages"]))

    def test_bundle_rejects_missing_extra_and_substituted_inputs(self):
        for key in (runner.PLAN_FILE, runner.AUTOMATION_PACKAGES[0]):
            files = dict(self.files); del files[key]
            with self.subTest(key=key), self.assertRaises(rm.ManifestError):
                runner.manifest_for(self.prepared, package(files), self.receipt)
        for files in (dict(self.files, **{"../../escape": b'x'}), dict(self.files, **{rm.INPUT_FILE: b'{}'})):
            with self.assertRaises(rm.ManifestError):
                runner.manifest_for(self.prepared, package(files), self.receipt)
        with self.assertRaises(rm.ManifestError):
            runner.bundle_files(b'x' * (rm.MAX_BUNDLE_BYTES + 1), self.prepared)

    def test_manifest_binds_packages_plan_and_object_version_to_approval(self):
        approval, verified = self.verified()
        self.assertEqual(verified["binding"]["kind"], "foundation")
        self.assertIsNone(verified["binding"]["foundation"])
        for name in (runner.PLAN_FILE, runner.AUTOMATION_PACKAGES[0]):
            changed = dict(self.files); changed[name] = b'substitution'
            with self.subTest(name=name), self.assertRaises(rm.ManifestError):
                runner.verify_release(self.prepared, self.manifest, package(changed), self.receipt, approval, EXECUTION)
        with self.assertRaises(rm.ManifestError):
            runner.verify_release(self.prepared, self.manifest, self.bundle, dict(self.receipt, version_id="other"), approval, EXECUTION)

    def test_native_review_and_artifact_provenance_are_required(self):
        for mutation in (lambda: self.github.reviews.clear(), lambda: self.github.environment.update(can_admins_bypass=True),
                         lambda: self.github.artifacts["70"].update(name="application-approval-123-1")):
            mutation()
            with self.assertRaises(rm.ManifestError):
                self.verified()

    def test_downloads_are_explicit_versions_and_verify_encryption(self):
        self.verified()
        self.assertTrue(all(r["VersionId"] in {"manifest-version", "bundle-version"} for r in self.s3.requests))
        self.s3.overrides["SSEKMSKeyId"] = TARGET["backend"]["kms_key_id"]
        with self.assertRaises(rm.ManifestError):
            self.verified()

    def test_reserve_blocks_existing_eligibility_before_apply(self):
        self.record.update(eligibility="ELIGIBLE", publication=self.observed())
        self.store = rc.MemoryStore([self.record])
        _, grant = self.claim()
        row = self.store.read(["ENVIRONMENT"])[0]
        self.assertEqual((row["eligibility"], row["eligibility_epoch"], row["publication"]), ("BLOCKED", 5, None))
        self.assertEqual(row["active_operation_id"], grant["claim"]["operation_id"])

    def test_uninitialized_busy_and_repeated_admission_never_issue_new_permission(self):
        self.store = rc.MemoryStore([])
        with self.assertRaises(rm.ManifestError): self.claim()
        self.store = rc.MemoryStore([self.record]); self.claim()
        with self.assertRaises(rm.ManifestError): self.claim()
        approval, verified = self.verified()
        changed = deepcopy(verified); changed["binding"]["executor"]["run_id"] = "124"
        with self.assertRaises(rm.ManifestError):
            apply.admit(self.prepared, changed, self.execution("admit"), self.store, lambda _: self.publication)

    def test_exact_plan_apply_acceptance_and_publication_release_owner(self):
        grant, packet = self.execute()
        self.assertEqual((packet["terraform_exit_code"], packet["acceptance"]), (0, "PASSED"))
        self.assertEqual(packet["publication"], self.observed())
        self.assertEqual(sum(a[0] == "terraform" and a[2] == "apply" for a in self.commands), 1)
        result = self.finish(grant, packet)
        self.assertEqual(result["state"], "COMPLETED")
        row = self.store.read(["ENVIRONMENT"])[0]
        self.assertEqual((row["eligibility"], row["eligibility_epoch"], row["active_operation_id"]), ("ELIGIBLE", 6, None))

    def test_retirement_plan_fails_before_terraform_apply(self):
        self.retirement = True
        grant, packet = self.execute()
        self.assertFalse(any(a[0] == "terraform" and a[2] == "apply" for a in self.commands))
        self.assertEqual(packet["execution_status"], "UNKNOWN")
        self.assertEqual(self.finish(grant, packet)["state"], "RECOVERY_REQUIRED")

    def test_backend_redirect_fails_before_apply(self):
        self.backend_override = {"profile": "other"}
        grant, packet = self.execute()
        self.assertFalse(any(a[0] == "terraform" and a[2] == "apply" for a in self.commands))
        self.assertEqual(self.finish(grant, packet)["state"], "RECOVERY_REQUIRED")

    def test_failed_apply_retains_ownership(self):
        self.apply_exit = 1
        grant, packet = self.execute()
        self.assertEqual(packet["terraform_exit_code"], 1)
        self.assertEqual(self.finish(grant, packet)["state"], "RECOVERY_REQUIRED")
        self.assertIsNotNone(self.store.read(["ENVIRONMENT"])[0]["active_operation_id"])

    def test_failed_ecs_acceptance_cannot_publish_eligibility(self):
        self.acceptance_fails = True
        grant, packet = self.execute()
        self.assertEqual(packet["acceptance"], "FAILED")
        self.assertNotIn("publication", packet)
        self.assertEqual(self.finish(grant, packet)["state"], "RECOVERY_REQUIRED")

    def test_interrupted_executor_retains_uncertainty(self):
        self.interrupt = True
        grant, packet = self.execute()
        self.assertEqual(packet["execution_status"], "UNKNOWN")
        self.assertEqual(self.finish(grant, packet)["state"], "RECOVERY_REQUIRED")

    def test_missing_result_and_cancelled_job_do_not_release(self):
        _, grant = self.claim()
        self.assertEqual(self.finish(grant, None)["state"], "RECOVERY_REQUIRED")
        self.assertEqual(self.store.read(["ENVIRONMENT"])[0]["eligibility"], "BLOCKED")

    def test_cancelled_job_overrides_green_result(self):
        grant, packet = self.execute()
        next(j for j in self.github.jobs if j["name"] == runner.JOB_NAMES["apply"])["conclusion"] = "cancelled"
        self.assertEqual(self.finish(grant, packet)["state"], "RECOVERY_REQUIRED")

    def test_changed_current_publication_keeps_owner_blocked(self):
        grant, packet = self.execute()
        self.publication["Version"] += 1
        result = self.finish(grant, packet)
        self.assertNotEqual(result.get("state"), "COMPLETED")
        row = self.store.read(["ENVIRONMENT"])[0]
        self.assertEqual(row["eligibility"], "BLOCKED")
        self.assertIsNotNone(row["active_operation_id"])

    def test_publication_checks_source_identity_and_both_hashes(self):
        self.publication["Value"] = self.publication["Value"][:-1] + ',"label":"e\u0301"}'
        current = self.observed()
        self.assertNotEqual(current["raw_value_sha256"], current["terraform_value_sha256"])
        document = {"values": self.document()}
        self.assertEqual(runner.publication_from_state(document, self.prepared, lambda _: self.publication), current)
        for key, value in (("version", 1), ("value_sha256", current["raw_value_sha256"]), ("arn", "other")):
            altered = deepcopy(document); altered["values"]["outputs"]["foundation_application_contract"]["value"][key] = value
            with self.subTest(key=key), self.assertRaises(rm.ManifestError):
                runner.publication_from_state(altered, self.prepared, lambda _: self.publication)
        self.publication["Value"] = self.publication["Value"].replace(EXECUTION["commit_sha"], "f" * 40)
        with self.assertRaises(rm.ManifestError):
            runner.publication_from_state({"values": self.document()}, self.prepared, lambda _: self.publication)

    def test_legacy_guards_preserve_unregistered_and_read_only_paths(self):
        for operation in ("legacy-apply", "legacy-destroy", "reconcile-apply", "reconcile-plan"):
            runner.guard(EMPTY, EMPTY, "dev", operation)
            runner.guard(REGISTRY, EMPTY, "prod", operation)
        runner.guard(REGISTRY, EMPTY, "dev", "reconcile-plan")
        for operation in ("legacy-apply", "legacy-destroy", "reconcile-apply"):
            with self.subTest(operation=operation), self.assertRaises(rm.ManifestError):
                runner.guard(REGISTRY, EMPTY, "dev", operation)
            with self.subTest(application_registration=operation), self.assertRaises(rm.ManifestError):
                runner.guard(EMPTY, fixtures.fixtures.REGISTRY, "dev", operation)

    def test_malformed_registry_does_not_turn_guard_into_opt_out(self):
        for raw in (b'{}', b'{', b'{"schema_version":1,"targets":[]}', b'{"schema_version":1,"targets":{"dev":{}}}'):
            with self.subTest(raw=raw), self.assertRaises((rm.ManifestError, KeyError)):
                runner.guard(raw, EMPTY, "dev", "legacy-apply")

    def test_plan_preserves_exact_packages_and_private_environment(self):
        runner.run_plan(self.selected, self.execution("plan"), self.checkout, self.work, self.env, self.fake_terraform)
        self.assertEqual(runner.bundle_files((self.work / "plan.zip").read_bytes(), self.prepared), self.files)
        self.assertFalse(any(a[0] == "terraform" and a[2] == "apply" for a in self.commands))

    def test_upload_returns_versioned_candidate_and_never_execution_authority(self):
        runner.run_plan(self.selected, self.execution("plan"), self.checkout, self.work, self.env, self.fake_terraform)
        calls = []
        def put(**request):
            calls.append(request)
            return {"ResponseMetadata": {"HTTPStatusCode": 200, "RetryAttempts": 0}, "VersionId": f"v{len(calls)}",
                    **{k: request[k] for k in ("ChecksumSHA256", "ServerSideEncryption", "SSEKMSKeyId", "BucketKeyEnabled")}}
        handoff = runner.publish(self.selected, EXECUTION, self.checkout, self.work, Mock(put_object=put))
        self.assertFalse(handoff["execution_allowed"])
        self.assertEqual([c["Key"] for c in calls], ["foundation-plans/123/1/plan.zip", "foundation-plans/123/1/manifest.json"])
        self.assertEqual(handoff["manifest"]["version_id"], "v2")


class WorkflowTests(unittest.TestCase):
    def test_new_workflow_remains_disabled_and_uses_separate_credentials(self):
        text = (ROOT / ".github/workflows/foundation-release.yml").read_text()
        names = re.findall(r"^  ([a-z-]+):$", text.split("jobs:", 1)[1], re.M)
        self.assertEqual(names, ["resolve", "job-status", "plan", "approval", "admit", "apply", "outcome"])
        jobs = {name: text.split(f"\n  {name}:\n", 1)[1].split("\n  " + names[i+1] + ":\n", 1)[0]
                if i+1 < len(names) else text.split(f"\n  {name}:\n", 1)[1] for i, name in enumerate(names)}
        for name in ("job-status", "plan", "approval", "admit", "apply", "outcome"):
            self.assertRegex(jobs[name], r"    if:.*false")
        self.assertNotIn("id-token:", jobs["approval"])
        for name, roles in {"plan": ["execution.plan_role_arn", "artifacts.upload_role_arn"],
                            "apply": ["artifacts.download_role_arn", "execution.apply_role_arn"],
                            "admit": ["coordination.coordinator_role_arn"], "outcome": ["coordination.coordinator_role_arn"]}.items():
            observed = re.findall(r"role-to-assume:.*configuration\.([^ }]+)", jobs[name])
            self.assertEqual(observed, roles)
            self.assertEqual(jobs[name].count("role-chaining: false"), len(roles))
            self.assertEqual(jobs[name].count("unset-current-credentials: true"), len(roles))
        for name in ("admit", "outcome"):
            self.assertNotIn("setup-terraform@", jobs[name])
        self.assertEqual(json.loads((ROOT / ".github/foundation-release/targets.json").read_text())["targets"], {})

    def test_each_legacy_credential_path_is_guarded_using_current_inventory(self):
        for filename, operation in (("terraform-apply.yml", "legacy-apply"), ("terraform-destroy.yml", "legacy-destroy"),
                                    ("reconcile-workload-account.yml", "reconcile-apply")):
            text = (ROOT / ".github/workflows" / filename).read_text()
            steps = re.split(r"^ +-[ ]name:", text, flags=re.M)
            for i, step in enumerate(steps):
                if "uses: aws-actions/configure-aws-credentials@" not in step:
                    continue
                with self.subTest(filename=filename, credential_step=i):
                    self.assertIn("foundation_release.py guard", steps[i-1])
                    self.assertIn(operation, steps[i-1])
                    self.assertIn("ref: ${{ github.event.repository.default_branch }}", steps[i-2])
                    self.assertIn("persist-credentials: false", steps[i-2])


if __name__ == "__main__":
    unittest.main()

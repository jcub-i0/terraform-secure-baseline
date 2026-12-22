#!/usr/bin/env python3
"""Offline target/manifest contracts; all identities and artifact bytes are synthetic."""

from copy import deepcopy
from io import BytesIO
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from zipfile import ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/deployment"))
import release_coordinator as rc
import release_manifest as rm

REGISTRY = (ROOT / "scripts/tests/fixtures/release-manifest/targets.json").read_bytes()
ORIGIN = {"repository": "example/platform", "revision": "a" * 40}
SOURCE = {"repository": "example/application", "root": "infra/jobs", "ref": "refs/heads/main", "revision": "b" * 40}
EXECUTION = {"repository": "example/platform", "workflow_ref": "example/platform/.github/workflows/application-release.yml@refs/heads/main",
             "workflow_sha": "c" * 40, "commit_sha": "d" * 40, "run_id": "123", "run_attempt": 1,
             "ref": "refs/heads/main", "actor": "synthetic-owner", "triggering_actor": "synthetic-owner", "job": "plan"}
LOCKFILE = b'# Synthetic lockfile for offline tests only.\n'
INPUTS = b'{"jobs":{"worker":{"image_digest":"sha256:synthetic"}}}'
REFERENCE = {"uri": "offline://independently-verified-approval", "sha256": "e" * 64}


def status(target):
    return {"schema_version": 1, "command": "status", "status": "OBSERVED", "execution_allowed": False,
            "scope": rm.scope(target), "eligibility": "ELIGIBLE", "eligibility_epoch": 4,
            "environment_revision": 10, "active_operation_id": None,
            "publication": {"name": target["coordination"]["parameter_name"], "arn": target["coordination"]["parameter_arn"],
                            "version": 7, "foundation_revision": "f" * 40,
                            "raw_value_sha256": "1" * 64, "terraform_value_sha256": "2" * 64}}


def package(files):
    output = BytesIO()
    with ZipFile(output, "w") as archive:
        for name, data in files.items():
            archive.writestr(name, data)
    return output.getvalue()


def files_for(prepared):
    e = prepared["execution"]
    metadata = {"schema_version": 1, "plan_mode": prepared["resolved"]["mode"], "terraform_version": "1.17.1",
                "github": {"commit_sha": e["commit_sha"], "repository": e["repository"], "workflow_run_id": e["run_id"],
                           "workflow_run_attempt": str(e["run_attempt"]), "ref": e["ref"], "actor": e["actor"],
                           "triggering_actor": e["triggering_actor"], "workflow_ref": e["workflow_ref"]},
                "context": prepared["context"]}
    files = {rm.INPUT_FILE: rc.canonical(prepared["inputs"]), rm.LOCK_FILE: LOCKFILE,
             rm.PLAN_FILE: b"synthetic-binary-plan", rm.TEXT_FILE: b"synthetic-reviewable-plan",
             rm.METADATA_FILE: rc.canonical(metadata)}
    files[rm.CHECKSUM_FILE] = "".join(f"{rm.sha256(files[n])}  {n}\n" for n in
                                     (rm.PLAN_FILE, rm.TEXT_FILE, rm.METADATA_FILE)).encode()
    return files


class ManifestTests(unittest.TestCase):
    def setUp(self):
        self.resolved = rm.resolve_target(REGISTRY, origin=ORIGIN, target_id="reports-dev", mode="apply")
        self.target = self.resolved["configuration"]
        self.status = status(self.target)
        self.prepared = self.prepare()
        self.files = files_for(self.prepared)
        self.bundle = package(self.files)
        self.receipt = {"bucket": self.target["artifacts"]["bucket"], "key": "plans/reports/123/plan.zip", "version_id": "version-1"}
        self.manifest = rm.build_manifest(self.prepared, self.bundle, self.receipt)
        self.approval = rm.VerifiedApproval(deepcopy(REFERENCE), rm.sha256(self.manifest), rm.executor_binding(self.prepared))

    def prepare(self, **overrides):
        inputs = {"source": deepcopy(SOURCE), "execution": deepcopy(EXECUTION), "coordinator_status": deepcopy(self.status),
                  "application_inputs": INPUTS, "lockfile": LOCKFILE, "terraform_version": "1.17.1"}
        inputs.update(overrides)
        return rm.prepare_plan(self.resolved, **inputs)

    def verify(self, **overrides):
        inputs = {"prepared": self.prepared, "approval": self.approval, "executor": rm.executor_binding(self.prepared),
                  "bundle": self.bundle, "downloaded_object": self.receipt}
        inputs.update(overrides)
        return rm.verify_release(self.manifest, **inputs)

    def test_verified_binding_is_accepted_by_coordinator_without_execution(self):
        result = self.verify()
        self.assertEqual(result["status"], "VERIFIED")
        self.assertFalse(result["execution_allowed"])
        binding = result["binding"]
        self.assertEqual(binding["source_revision"], SOURCE["revision"])
        self.assertNotEqual(binding["source_revision"], binding["executor"]["workflow_sha"])
        self.assertEqual(binding["approval"], REFERENCE)
        env = {"pk": "ENVIRONMENT", "schema_version": 1, "scope": rm.scope(self.target), "revision": 10,
               "eligibility": "ELIGIBLE", "eligibility_epoch": 4, "publication": self.status["publication"],
               "active_operation_id": None, "updated_at": "synthetic"}
        context = rc.TrustedContext(rm.scope(self.target), self.target["coordination"]["parameter_name"], frozenset({"reserve"}), binding)
        result = rc.Coordinator(rc.MemoryStore([env]), context, lambda _: None).execute("reserve", binding=binding)
        self.assertEqual(result["status"], "COMMITTED")
        self.assertFalse(result["execution_allowed"])

    def test_unknown_target_and_destroy_without_permission_are_denied(self):
        for target_id, mode in (("unknown", "apply"), ("reports-dev", "destroy")):
            with self.assertRaises(rm.ManifestError):
                rm.resolve_target(REGISTRY, origin=ORIGIN, target_id=target_id, mode=mode)

    def test_explicit_destroy_mode_does_not_become_apply(self):
        registry = json.loads(REGISTRY)
        registry["targets"]["reports-dev"]["allowed_modes"].append("destroy")
        self.resolved = rm.resolve_target(rc.canonical(registry), origin=ORIGIN, target_id="reports-dev", mode="destroy")
        prepared = self.prepare()
        bundle = package(files_for(prepared))
        manifest = rm.build_manifest(prepared, bundle, self.receipt)
        approval = rm.VerifiedApproval(REFERENCE, rm.sha256(manifest), rm.executor_binding(prepared))
        result = rm.verify_release(manifest, prepared=prepared, approval=approval, executor=rm.executor_binding(prepared),
                                   bundle=bundle, downloaded_object=self.receipt)
        self.assertEqual(result["binding"]["mode"], "destroy")
        self.assertFalse(result["execution_allowed"])

    def test_duplicate_keys_and_unsupported_registry_schema_fail(self):
        for data in (b'{"schema_version":1,"schema_version":1,"targets":{}}',
                     rc.canonical(dict(json.loads(REGISTRY), schema_version=True)),
                     rc.canonical(dict(json.loads(REGISTRY), schema_version=2))):
            with self.assertRaises(rm.ManifestError):
                rm.resolve_target(data, origin=ORIGIN, target_id="reports-dev", mode="apply")

    def test_backend_and_authority_invariants(self):
        for section, field, value in (("backend", "encrypt", False), ("backend", "use_lockfile", False),
                                     ("backend", "workspace", "production"), ("backend", "key", "foundation.tfstate"),
                                     ("backend", "allowed_account_ids", ["999999999999"]),
                                     ("execution", "apply_role_arn", self.target["execution"]["plan_role_arn"]),
                                     ("execution", "apply_role_arn", "arn:aws:iam::999999999999:role/apply"),
                                     ("artifacts", "key_prefix", "plans/"),
                                     ("artifacts", "bucket", self.target["backend"]["bucket"])):
            with self.subTest(field=field):
                registry = json.loads(REGISTRY)
                registry["targets"]["reports-dev"][section][field] = value
                with self.assertRaises(rm.ManifestError):
                    rm.resolve_target(rc.canonical(registry), origin=ORIGIN, target_id="reports-dev", mode="apply")

    def test_checkout_root_confines_paths_and_rejects_symlinks(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "infra/jobs").mkdir(parents=True)
            (root / "linked").symlink_to(root / "infra", target_is_directory=True)
            self.assertEqual(rm.checkout_root(root, "."), root)
            self.assertEqual(rm.checkout_root(root, "infra/jobs"), root / "infra/jobs")
            for path in ("../escape", "/absolute", "infra//jobs", "infra/./jobs", "linked/jobs", "infra\\jobs"):
                with self.assertRaises(rm.ManifestError):
                    rm.checkout_root(root, path)

    def test_source_and_execution_cannot_choose_another_target_or_workflow(self):
        for group, key, value in (("source", "repository", "example/other"), ("source", "root", "infra/other"),
                                  ("source", "ref", "refs/heads/unreviewed"),
                                  ("execution", "repository", "example/application"),
                                  ("execution", "job", "unapproved-plan-job"),
                                  ("execution", "workflow_ref", EXECUTION["workflow_ref"] + "-other")):
            candidate = deepcopy(SOURCE if group == "source" else EXECUTION)
            candidate[key] = value
            with self.assertRaises(rm.ManifestError):
                self.prepare(**{group: candidate})

    def test_protected_inputs_come_from_target_and_approved_publication(self):
        inputs = self.prepared["inputs"]
        self.assertEqual(inputs["expected_publication"]["value_sha256"], "2" * 64)
        self.assertEqual(self.prepared["foundation"]["publication"]["raw_value_sha256"], "1" * 64)
        self.assertEqual(inputs["runtime_permissions_boundary_arns"], self.target["runtime_permissions_boundary_arns"])
        self.assertNotIn("workspace", self.prepared["backend"])
        for key in ("account_id", "primary_region", "expected_publication", "runtime_permissions_boundary_arns", "extra"):
            with self.assertRaises(rm.ManifestError):
                self.prepare(application_inputs=rc.canonical({"jobs": {}, key: "substitution"}))

    def test_application_inputs_cannot_choose_catalog_authority_or_launcher_revisions(self):
        for key in ('catalog', 'catalog_json', 'catalog_sha256', 'catalog_uri', 'approved_launcher_task_definition_arns'):
            with self.subTest(key=key), self.assertRaisesRegex(rm.ManifestError, 'UNDECLARED_OR_PROTECTED_INPUT'):
                self.prepare(application_inputs=rc.canonical({'jobs': {}, key: 'substitution'}))

    def test_unapproved_or_foreign_status_cannot_prepare_a_plan(self):
        for key, value in (("eligibility", "BLOCKED"), ("publication", None), ("scope", {}),
                           ("execution_allowed", True), ("eligibility_epoch", 0)):
            with self.assertRaises(rm.ManifestError):
                self.prepare(coordinator_status=dict(self.status, **{key: value}))

    def test_record_revision_changes_do_not_invalidate_an_unchanged_epoch(self):
        prepared = self.prepare(coordinator_status=dict(self.status, environment_revision=500))
        self.assertEqual(self.verify(prepared=prepared)["status"], "VERIFIED")

    def test_epoch_and_every_publication_identity_change_reject_saved_plan(self):
        candidates = [dict(self.status, eligibility_epoch=5)]
        for key, value in (("version", 8), ("foundation_revision", "0" * 40),
                           ("raw_value_sha256", "3" * 64), ("terraform_value_sha256", "4" * 64)):
            candidate = deepcopy(self.status)
            candidate["publication"][key] = value
            candidates.append(candidate)
        for candidate in candidates:
            with self.assertRaises(rm.ManifestError):
                self.verify(prepared=self.prepare(coordinator_status=candidate))

    def test_source_run_attempt_and_workflow_revision_changes_require_new_plan(self):
        for source, execution in ((dict(SOURCE, revision="0" * 40), EXECUTION),
                                  (SOURCE, dict(EXECUTION, run_attempt=2)),
                                  (SOURCE, dict(EXECUTION, workflow_sha="0" * 40))):
            with self.assertRaises(rm.ManifestError):
                self.verify(prepared=self.prepare(source=source, execution=execution))

    def test_unrelated_registry_changes_preserve_selected_target(self):
        registry = json.loads(REGISTRY)
        registry["targets"]["unrelated"] = {"unused": "not selected"}
        self.resolved = rm.resolve_target(rc.canonical(registry), origin=dict(ORIGIN, revision="0" * 40), target_id="reports-dev", mode="apply")
        self.assertEqual(self.verify(prepared=self.prepare())["status"], "VERIFIED")

    def test_selected_backend_or_approval_origin_change_rejects_manifest(self):
        for section, key, value in (("backend", "bucket", "unit-other-state"),
                                     ("execution", "apply_role_arn", "arn:aws:iam::123456789012:role/other-apply")):
            registry = json.loads(REGISTRY)
            registry["targets"]["reports-dev"][section][key] = value
            self.resolved = rm.resolve_target(rc.canonical(registry), origin=ORIGIN, target_id="reports-dev", mode="apply")
            with self.assertRaises(rm.ManifestError):
                self.verify(prepared=self.prepare())
        self.resolved = rm.resolve_target(REGISTRY, origin=dict(ORIGIN, repository="example/another-platform"), target_id="reports-dev", mode="apply")
        with self.assertRaises(rm.ManifestError):
            self.verify(prepared=self.prepare())

    def test_manifest_raw_bytes_are_bound_to_independent_approval(self):
        for manifest in (self.manifest + b"\n", self.manifest.replace(b'"schema_version":2', b'"schema_version":3', 1)):
            with self.assertRaises(rm.ManifestError):
                rm.verify_release(manifest, prepared=self.prepared, approval=self.approval, executor=rm.executor_binding(self.prepared),
                                  bundle=self.bundle, downloaded_object=self.receipt)

    def test_approval_does_not_enable_unknown_or_type_substituted_manifests(self):
        candidates = [dict(json.loads(self.manifest), schema_version=True),
                      dict(json.loads(self.manifest), schema_version=3)]
        changed = json.loads(self.manifest)
        changed["execution"]["run_attempt"] = True
        candidates.append(changed)
        for candidate in candidates:
            manifest = rc.canonical(candidate)
            approval = rm.VerifiedApproval(REFERENCE, rm.sha256(manifest), rm.executor_binding(self.prepared))
            with self.assertRaises(rm.ManifestError):
                rm.verify_release(manifest, prepared=self.prepared, approval=approval, executor=rm.executor_binding(self.prepared),
                                  bundle=self.bundle, downloaded_object=self.receipt)

    def test_caller_approval_flag_and_wrong_executor_are_denied(self):
        for approval in ({"approved": True, "manifest_sha256": rm.sha256(self.manifest)},
                         rm.VerifiedApproval(REFERENCE, rm.sha256(self.manifest), dict(self.approval.executor, job="another-job"))):
            with self.assertRaises(rm.ManifestError):
                self.verify(approval=approval)

    def test_approved_manifest_cannot_be_used_by_another_actual_executor(self):
        for key, value in (("job", "another-job"), ("run_id", "456"), ("run_attempt", 2), ("workflow_sha", "0" * 40)):
            with self.assertRaises(rm.ManifestError):
                self.verify(executor=dict(rm.executor_binding(self.prepared), **{key: value}))

    def test_object_version_and_application_prefix_are_bound(self):
        for key, value in (("bucket", "other-bucket"), ("key", "plans/billing/123/plan.zip"),
                           ("version_id", "null"), ("version_id", "version-2")):
            with self.assertRaises(rm.ManifestError):
                self.verify(downloaded_object=dict(self.receipt, **{key: value}))

    def test_changed_artifact_inputs_lockfile_or_checksums_are_rejected(self):
        for name in rm.BUNDLE_FILES:
            with self.subTest(name=name):
                files = dict(self.files)
                files[name] += b"substitution"
                with self.assertRaises(rm.ManifestError):
                    self.verify(bundle=package(files))

    def test_recomputed_uploader_checksums_do_not_replace_approval(self):
        files = dict(self.files, **{rm.PLAN_FILE: b"different-binary-plan"})
        files[rm.CHECKSUM_FILE] = "".join(f"{rm.sha256(files[n])}  {n}\n" for n in
                                        (rm.PLAN_FILE, rm.TEXT_FILE, rm.METADATA_FILE)).encode()
        bundle = package(files)
        substituted = rm.build_manifest(self.prepared, bundle, self.receipt)
        with self.assertRaises(rm.ManifestError):
            rm.verify_release(substituted, prepared=self.prepared, approval=self.approval, executor=rm.executor_binding(self.prepared),
                              bundle=bundle, downloaded_object=self.receipt)

    def test_archive_members_are_exact_regular_files(self):
        for files in ({k: v for k, v in self.files.items() if k != rm.INPUT_FILE},
                      dict(self.files, **{"../escape": b"x"}), dict(self.files, **{"manifest.json": self.manifest})):
            with self.assertRaises(rm.ManifestError):
                rm.build_manifest(self.prepared, package(files), self.receipt)
        output = BytesIO()
        with ZipFile(output, "w") as archive:
            for name, content in self.files.items():
                entry = ZipInfo(name)
                entry.create_system = 3
                entry.external_attr = ((stat.S_IFLNK | 0o777) if name == rm.INPUT_FILE else (stat.S_IFREG | 0o600)) << 16
                archive.writestr(entry, content)
        with self.assertRaises(rm.ManifestError):
            rm.build_manifest(self.prepared, output.getvalue(), self.receipt)

    def test_manifest_keeps_plaintext_inputs_outside_metadata(self):
        prepared = self.prepare(application_inputs=b'{"jobs":{"worker":{"environment_variables":{"SYNTHETIC":"sensitive-marker"}}}}')
        manifest = rm.build_manifest(prepared, package(files_for(prepared)), self.receipt)
        self.assertNotIn(b"sensitive-marker", manifest)
        self.assertEqual(set(json.loads(manifest)["inputs"]), {rm.INPUT_FILE})

    def test_toolchain_and_lockfile_changes_require_new_plan(self):
        with self.assertRaises(rm.ManifestError):
            self.prepare(terraform_version="different-version")
        with self.assertRaises(rm.ManifestError):
            self.verify(prepared=self.prepare(lockfile=LOCKFILE + b"changed"))

    @unittest.skipUnless(shutil.which("jq"), "artifact helper requires jq")
    def test_existing_artifact_helper_output_is_consumed_without_changes(self):
        # This executable only emits fixture bytes; no Terraform/AWS invocation.
        fake = '''#!/usr/bin/env python3
import json, pathlib, sys
args = [a for a in sys.argv[1:] if not a.startswith('-chdir=')]
if args[0] == 'version':
    print(json.dumps({'terraform_version': '1.17.1'}))
elif args[0] == 'plan':
    pathlib.Path(next(a[5:] for a in args if a.startswith('-out='))).write_bytes(b'synthetic-binary-plan')
elif args[0] == 'show':
    print(json.dumps({'resource_changes': []}) if '-json' in args else 'synthetic-reviewable-plan')
else:
    sys.exit(1)
'''
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "bin").mkdir()
            command = root / "bin/terraform"
            command.write_text(fake)
            command.chmod(0o700)
            env = dict(os.environ, PATH=str(root / "bin") + os.pathsep + os.environ["PATH"])
            for name, value in {"GITHUB_SHA": EXECUTION["commit_sha"], "GITHUB_REPOSITORY": EXECUTION["repository"],
                                "GITHUB_RUN_ID": EXECUTION["run_id"], "GITHUB_RUN_ATTEMPT": "1", "GITHUB_REF": EXECUTION["ref"],
                                "GITHUB_ACTOR": EXECUTION["actor"], "GITHUB_TRIGGERING_ACTOR": EXECUTION["triggering_actor"],
                                "GITHUB_WORKFLOW_REF": EXECUTION["workflow_ref"]}.items():
                env[name] = value
            result = subprocess.run(["bash", str(ROOT / "scripts/deployment/terraform-plan-artifact.sh"), "create", "--mode", "apply",
                                     "--working-directory", str(root), "--artifact-directory", str(root / "artifact"),
                                     "--artifact-basename", "application", "--context-json", rc.canonical(self.prepared["context"]).decode()],
                                    env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            files = {p.name: p.read_bytes() for p in (root / "artifact").iterdir()}
            files.update({rm.LOCK_FILE: LOCKFILE, rm.INPUT_FILE: rc.canonical(self.prepared["inputs"])})
            self.assertEqual(json.loads(rm.build_manifest(self.prepared, package(files), self.receipt))["source"], SOURCE)


if __name__ == "__main__":
    unittest.main()

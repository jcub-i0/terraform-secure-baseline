#!/usr/bin/env python3
"""Inspect nested resources in the application_jobs Terraform test plans.

Run after initializing the module with -backend=false. No state or apply is
needed. The approved plan is the reference for both stages of registration.
"""

import json
from pathlib import Path
import subprocess
import sys
import unittest


MODULE = Path(__file__).resolve().parents[2] / "modules/application_jobs"
sys.path.insert(0, str(MODULE.parents[1] / "scripts/deployment"))
import job_launchers
import release_manifest as rm

TASK = 'module.ecs_task.aws_ecs_task_definition.jobs["report"]'
LAUNCHER = 'module.ecs_job_broker.aws_iam_role_policy.job_launch["report"]'
RULE = "module.ecs_job_broker.aws_cloudwatch_event_rule.broker_completion[0]"
FAMILY = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-"


def registration_plans():
    plans = {}
    errors = []
    command = ["terraform", "test", "-filter=tests/revision_registration.tftest.hcl",
               "-verbose", "-json", "-no-color"]
    with subprocess.Popen(command, cwd=MODULE, stdout=subprocess.PIPE, text=True) as process:
        for line in process.stdout:
            event = json.loads(line)
            if event.get("@level") == "error":
                errors.append(event["@message"])
            if "test_plan" in event:
                plans[event["@testrun"]] = {
                    resource["address"]: resource["change"]
                    for resource in event["test_plan"]["resource_changes"]
                    if resource["address"] in (TASK, LAUNCHER, RULE)
                }
                plans[event["@testrun"]]["outputs"] = event["test_plan"]["output_changes"]
                plans[event["@testrun"]]["iam"] = [
                    r for r in event["test_plan"]["resource_changes"]
                    if r["mode"] == "managed" and r["type"] in ("aws_iam_role", "aws_iam_role_policy")
                ]
    if process.returncode:
        raise RuntimeError("Terraform test failed: " + "\n".join(errors))
    return plans


class JobRevisionRegistration(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        plans = registration_plans()
        cls.approved = plans["approved_worker"]
        cls.pending = plans["register_worker"]
        cls.registered = plans["registered_worker_before_promotion"]
        cls.promoted = plans["promote_worker"]
        cls.rollback = plans["rollback_worker"]
        cls.legacy = plans["legacy_null_launcher_selection"]

    def test_new_worker_image_preserves_family_roles_and_retention(self):
        for plan, digest in ((self.approved, "a"), (self.pending, "b"), (self.registered, "b")):
            task = plan[TASK]["after"]
            self.assertTrue(task["skip_destroy"])
            image = json.loads(task["container_definitions"])[0]["image"]
            self.assertEqual(image, "123456789012.dkr.ecr.us-east-1.amazonaws.com/unit-staging-worker@sha256:" + digest * 64)
            for field in ("family", "execution_role_arn", "task_role_arn"):
                self.assertEqual(task[field], self.approved[TASK]["after"][field])
        self.assertEqual(self.approved[TASK]["after"]["arn"], FAMILY + "report:17")
        self.assertTrue(self.pending[TASK]["after_unknown"]["arn"])
        self.assertEqual(self.registered[TASK]["after"]["arn"], FAMILY + "report:18")

    def test_approved_launcher_and_completion_scope(self):
        policy = json.loads(self.approved[LAUNCHER]["after"]["policy"])
        self.assertEqual([s["Resource"] for s in policy["Statement"] if s["Action"] == "ecs:RunTask"],
                         [FAMILY + "report:17"])
        pattern = json.loads(self.approved[RULE]["after"]["event_pattern"])
        self.assertCountEqual(pattern["detail"]["taskDefinitionArn"],
                              [{"prefix": FAMILY + key + ":"} for key in ("report", "retired")])

    def test_registration_keeps_the_approved_launcher_policy_known(self):
        self.assertFalse(self.pending[LAUNCHER]["after_unknown"].get("policy"),
                         "The candidate ARN is unknown, but the launcher must still authorize revision 17.")
        self.assertEqual(json.loads(self.pending[LAUNCHER]["after"]["policy"]),
                         json.loads(self.approved[LAUNCHER]["after"]["policy"]))

    def test_registration_keeps_the_completion_pattern_known(self):
        self.assertFalse(self.pending[RULE]["after_unknown"].get("event_pattern"),
                         "Completion families must be known before ECS assigns a new revision.")
        self.assertEqual(json.loads(self.pending[RULE]["after"]["event_pattern"]),
                         json.loads(self.approved[RULE]["after"]["event_pattern"]))

    def test_registered_revision_does_not_promote_the_launcher(self):
        policy = json.loads(self.registered[LAUNCHER]["after"]["policy"])
        self.assertEqual(
            [s["Resource"] for s in policy["Statement"] if s["Action"] == "ecs:RunTask"],
            [FAMILY + "report:17"],
            "Registering revision 18 must not replace the launcher's approval for revision 17.",
        )
        self.assertEqual(policy, json.loads(self.approved[LAUNCHER]["after"]["policy"]))

    def test_protected_verifier_reads_rendered_job_outputs_and_inline_policies(self):
        # Terraform test emits change objects, including partially known outputs.
        # Project the same attributes read by the release runner from show -json.
        role = "arn:aws:iam::123456789012:role/unit-staging-reports-report-"
        binding = {"task_definition_arn": FAMILY + "report:17", "launcher_role_arn": role + "launcher",
                   "execution_role_arn": role + "ecs-execution", "task_role_arn": role + "ecs-task"}
        manifest = {"inventory": {"jobs": {"report": binding}}, "build_catalog": {
            "cluster_arn": "arn:aws:ecs:us-east-1:123456789012:cluster/unit-staging-ecs"}}
        for plan, revision in ((self.pending, "17"), (self.registered, "17"),
                               (self.promoted, "18"), (self.rollback, "17")):
            selection = {"report": FAMILY + "report:" + revision}
            target = {job_launchers.SELECTION: selection, "broker_artifact": {"manifest": manifest}}
            prepared = {"resolved": {"configuration": target}, "inputs": {job_launchers.SELECTION: selection}}
            changes = plan["outputs"]
            resources = [{"address": r["address"], "type": r["type"], "values": r["change"]["after"]}
                         for r in plan["iam"]]
            values = {"outputs": {"foundation": {"value": changes["foundation"]["after"]},
                                  "launcher_task_definition_arns": {
                "value": changes["launcher_task_definition_arns"]["after"]}},
                "root_module": {"resources": resources}}
            job_launchers.verify(values, prepared, output_changes=changes, resource_changes=plan["iam"])
            if plan is self.promoted:
                with self.assertRaisesRegex(rm.ManifestError, "LAUNCHER_POLICY_CHANGED"):
                    grant, = [r for r in resources if r["address"] == LAUNCHER]
                    grant["values"] = self.registered[LAUNCHER]["after"]
                    job_launchers.verify(values, prepared, output_changes=changes, resource_changes=plan["iam"])

    def test_resolved_revision_preserves_the_completion_pattern(self):
        self.assertEqual(json.loads(self.registered[RULE]["after"]["event_pattern"]),
                         json.loads(self.approved[RULE]["after"]["event_pattern"]))

    def test_promotion_changes_only_the_run_task_revision_in_the_policy(self):
        expected = json.loads(self.approved[LAUNCHER]["after"]["policy"])
        launch, = (s for s in expected["Statement"] if s["Action"] == "ecs:RunTask")
        launch["Resource"] = FAMILY + "report:18"
        for plan in (self.promoted, self.legacy):
            self.assertEqual(json.loads(plan[LAUNCHER]["after"]["policy"]), expected)
        self.assertEqual(json.loads(self.rollback[LAUNCHER]["after"]["policy"]),
                         json.loads(self.approved[LAUNCHER]["after"]["policy"]))
        for plan in (self.promoted, self.rollback):
            self.assertEqual(plan[TASK]["after"], self.registered[TASK]["after"])
            self.assertEqual(plan[RULE]["after"]["event_pattern"], self.approved[RULE]["after"]["event_pattern"])


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Inspect nested resources in the application_jobs Terraform test plans.

Run after initializing the module with -backend=false. No state or apply is
needed. The approved plan is the reference for both stages of registration.
"""

from copy import deepcopy
import json
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import Mock


MODULE = Path(__file__).resolve().parents[2] / "modules/application_jobs"
sys.path.insert(0, str(MODULE.parents[1] / "scripts/deployment"))
import job_launchers
import release_manifest as rm

TASK = 'module.ecs_task.aws_ecs_task_definition.jobs["report"]'
LAUNCHER = 'module.ecs_job_broker.aws_iam_role_policy.job_launch["report"]'
ROLE = 'module.ecs_job_broker.aws_iam_role.launcher["report"]'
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

    def prepared(self, revision):
        role = "arn:aws:iam::123456789012:role/unit-staging-reports-report-"
        binding = {"task_definition_arn": FAMILY + "report:17", "launcher_role_arn": role + "launcher",
                   "execution_role_arn": role + "ecs-execution", "task_role_arn": role + "ecs-task"}
        manifest = {"inventory": {"jobs": {"report": binding}}, "build_catalog": {
            "cluster_arn": "arn:aws:ecs:us-east-1:123456789012:cluster/unit-staging-ecs"}}
        selection = {"report": FAMILY + "report:" + revision}
        target = {job_launchers.SELECTION: selection, "broker_artifact": {"manifest": manifest},
                  "cloud_name": "unit", "environment": "staging", "application_id": "reports",
                  "runtime_permissions_boundary_arns": {
                      "unit-staging-reports-report-launcher":
                          "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-launcher-boundary"}}
        return {"resolved": {"configuration": target}, "inputs": {job_launchers.SELECTION: deepcopy(selection)}}

    def test_protected_verifier_reads_rendered_job_outputs_and_inline_policies(self):
        # Terraform test emits change objects, including partially known outputs.
        # Project the same attributes read by the release runner from show -json.
        for plan, revision in ((self.pending, "17"), (self.registered, "17"),
                               (self.promoted, "18"), (self.rollback, "17")):
            prepared = self.prepared(revision)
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

    def promotion(self, *, rollback=False, observed=False):
        # The native runs are separate create plans. Project an existing launcher's
        # in-place update from their rendered grants, with synthetic stable role
        # identity and trust. Keep the reviewed changes independent of readback.
        prior, current = (self.promoted, self.rollback) if rollback else (self.registered, self.promoted)
        before, after = (deepcopy(plan[LAUNCHER]["after"]) for plan in (prior, current))
        role = deepcopy(next(r["change"]["after"] for r in prior["iam"] if r["address"] == ROLE))
        role.update(unique_id="AROA10000000000000000", managed_policy_arns=[],
                    assume_role_policy=json.dumps({"Version": "2012-10-17", "Statement": [{
                        "Effect": "Allow", "Action": "sts:AssumeRole", "Principal": {
                            "AWS": "arn:aws:iam::123456789012:role/unit-staging-reports-job-broker-execution"}}]}),
                    inline_policy=[{"name": before["name"], "policy": before["policy"]}])
        changes = [
            {"address": ROLE, "mode": "managed", "type": "aws_iam_role",
             "change": {"actions": ["no-op"], "before": deepcopy(role), "after": deepcopy(role)}},
            {"address": LAUNCHER, "mode": "managed", "type": "aws_iam_role_policy",
             "change": {"actions": ["update"], "before": before, "after": deepcopy(after)}},
        ]
        # An independent read sees the new document on both resources. The saved
        # plan can still show the previous document on the unchanged parent role.
        if observed:
            role["inline_policy"][0]["policy"] = after["policy"]
        resources = [{"address": ROLE, "type": "aws_iam_role", "values": role},
                     {"address": LAUNCHER, "type": "aws_iam_role_policy", "values": after}]
        selection = "launcher_task_definition_arns"
        outputs = {k: {"value": deepcopy(current["outputs"][k]["after"])}
                   for k in ("foundation", "jobs", selection)}
        output_change = {"actions": ["update"], "before": deepcopy(prior["outputs"][selection]["after"]),
                         "after": deepcopy(outputs[selection]["value"])}
        return dict(values={"root_module": {"resources": resources}, "outputs": outputs},
                    prepared=self.prepared("17" if rollback else "18"), resource_changes=changes,
                    output_changes=None if observed else {selection: output_change}, applied=observed)

    def test_promotion_and_rollback_accept_exact_update_and_converged_readback(self):
        for rollback in (False, True):
            for observed in (False, True):
                with self.subTest(rollback=rollback, observed=observed):
                    case = self.promotion(rollback=rollback, observed=observed)
                    case["resource_changes"].append({"mode": "data", "type": "aws_iam_policy_document",
                                                       "change": {"actions": ["read"]}})
                    effect = job_launchers.verify(**case)
                    if observed:
                        self.assertIsNone(effect)
                    else:
                        self.assertEqual(effect.address, LAUNCHER)

    def test_only_the_exact_reviewed_iam_request_matches(self):
        promotion = job_launchers.verify(**self.promotion())
        grant = self.promoted[LAUNCHER]["after"]
        request = {"RoleName": grant["role"], "PolicyName": grant["name"],
                   "PolicyDocument": json.dumps(json.loads(grant["policy"]), sort_keys=True)}
        promotion.verify_request("PutRolePolicy", request)
        with self.assertRaises(rm.ManifestError):
            promotion.verify_request("DeleteRolePolicy", request)
        for field, value in (("RoleName", "other"), ("PolicyName", "other"), ("Extra", "unapproved"),
                             ("PolicyDocument", self.registered[LAUNCHER]["after"]["policy"]),
                             ("PolicyDocument", '{"Version":"other",' + grant["policy"][1:])):
            with self.subTest(field=field), self.assertRaises(rm.ManifestError):
                promotion.verify_request("PutRolePolicy", {**request, field: value})

    def iam_reader(self, case):
        role = case["resource_changes"][0]["change"]["before"]
        grant = case["resource_changes"][1]["change"]["before"]
        reader = Mock(spec=["get_role", "list_role_policies", "list_attached_role_policies", "get_role_policy"])
        reader.get_role.return_value = {"Role": {
            "Arn": role["arn"], "RoleName": role["name"], "RoleId": role["unique_id"],
            "PermissionsBoundary": {"PermissionsBoundaryType": "Policy",
                                    "PermissionsBoundaryArn": role["permissions_boundary"]},
            "AssumeRolePolicyDocument": json.loads(role["assume_role_policy"])}}
        reader.list_role_policies.return_value = {"PolicyNames": [grant["name"]], "IsTruncated": False}
        reader.list_attached_role_policies.return_value = {"AttachedPolicies": [], "IsTruncated": False}
        reader.get_role_policy.return_value = {"RoleName": grant["role"], "PolicyName": grant["name"],
                                               "PolicyDocument": json.loads(grant["policy"])}
        return reader

    def test_independent_iam_reads_distinguish_before_and_after_in_both_directions(self):
        for rollback in (False, True):
            case = self.promotion(rollback=rollback)
            promotion = job_launchers.verify(**case)
            reader = self.iam_reader(case)
            promotion.verify_iam(reader, after=False)
            grant = case["resource_changes"][1]["change"]["after"]
            reader.get_role_policy.assert_called_once_with(RoleName=grant["role"], PolicyName=grant["name"])
            with self.assertRaisesRegex(rm.ManifestError, "LAUNCHER_POLICY_CHANGED"):
                promotion.verify_iam(reader, after=True)
            reader.get_role_policy.return_value["PolicyDocument"] = json.loads(grant["policy"])
            promotion.verify_iam(reader, after=True)
            with self.assertRaisesRegex(rm.ManifestError, "LAUNCHER_POLICY_CHANGED"):
                promotion.verify_iam(reader, after=False)

    def test_independent_iam_reads_require_complete_inventory_and_original_role(self):
        case = self.promotion()
        promotion = job_launchers.verify(**case)
        for method, field, value in (
            ("get_role", "RoleId", "AROA20000000000000000"),
            ("get_role", "PermissionsBoundary", None),
            ("get_role", "AssumeRolePolicyDocument", {}),
            ("list_role_policies", "IsTruncated", True),
            ("list_role_policies", "PolicyNames", [promotion.policy_name, "extra"]),
            ("list_attached_role_policies", "IsTruncated", True),
            ("list_attached_role_policies", "AttachedPolicies", [{"PolicyName": "extra"}]),
            ("get_role_policy", "PolicyName", "other"),
            ("get_role_policy", "RoleName", "other"),
        ):
            reader = self.iam_reader(case)
            response = getattr(reader, method).return_value
            response.get("Role", response)[field] = value
            with self.subTest(method=method, field=field), self.assertRaises(rm.ManifestError):
                promotion.verify_iam(reader, after=False)

    def test_promotion_requires_a_complete_isolated_plan(self):
        for mutation in ("drift", "duplicate", "unknown", "moved", "unapproved boundary", "missing selection",
                         "other output", "additional deletion", "unapproved trust"):
            case = self.promotion()
            role, grant = case["resource_changes"]
            if mutation == "drift":
                case["resource_drift"] = [{"mode": "managed", "address": RULE, "change": {"actions": ["update"]}}]
            elif mutation == "duplicate":
                case["resource_changes"].append(deepcopy(grant))
            elif mutation == "unknown":
                grant["change"]["after_unknown"] = {"policy": True}
            elif mutation == "moved":
                grant["previous_address"] = "aws_iam_role_policy.other"
            elif mutation == "missing selection":
                case["output_changes"] = None
            elif mutation == "other output":
                case["output_changes"]["broker"] = {"actions": ["update"]}
            elif mutation == "additional deletion":
                case["resource_changes"].append({"address": "aws_iam_role_policy.retired",
                    "type": "aws_iam_role_policy", "change": {"actions": ["delete"], "before": grant["change"]["before"]}})
            elif mutation == "unapproved trust":
                for image in (role["change"]["before"], role["change"]["after"],
                              case["values"]["root_module"]["resources"][0]["values"]):
                    image["assume_role_policy"] = image["assume_role_policy"].replace("job-broker-execution", "another")
            else:
                case["prepared"]["resolved"]["configuration"]["runtime_permissions_boundary_arns"].clear()
            with self.subTest(mutation=mutation), self.assertRaises(rm.ManifestError):
                job_launchers.verify(**case)

    def test_promotion_rejects_substituted_policy_arguments_in_the_saved_change(self):
        # Keep the projected values correct and change only the proposed write.
        for field, value in (("role", "other-launcher"), ("name", "other-policy"),
                             ("policy", self.registered[LAUNCHER]["after"]["policy"])):
            case = self.promotion()
            proposed = case["resource_changes"][1]["change"]["after"]
            self.assertNotEqual(proposed[field], value)
            proposed[field] = value
            with self.subTest(field=field), self.assertRaises(rm.ManifestError):
                job_launchers.verify(**case)

    def test_promotion_requires_the_reviewed_previous_revision(self):
        case = self.promotion()
        # A consistent old mirror and policy are insufficient if the previously
        # selected revision was 17 and the observed policy actually grants 19.
        role, grant = case["resource_changes"]
        stale = grant["change"]["before"]["policy"].replace("report:17", "report:19")
        self.assertNotEqual(stale, grant["change"]["before"]["policy"])
        grant["change"]["before"]["policy"] = stale
        for image in (role["change"]["before"], role["change"]["after"],
                      case["values"]["root_module"]["resources"][0]["values"]):
            image["inline_policy"][0]["policy"] = stale
        with self.assertRaises(rm.ManifestError):
            job_launchers.verify(**case)

    def test_promotion_cannot_include_an_unrelated_managed_update(self):
        case = self.promotion()
        rule = deepcopy(self.promoted[RULE]["after"])
        changed = dict(rule, description="unreviewed change")
        case["resource_changes"].append({"address": RULE, "mode": "managed", "type": "aws_cloudwatch_event_rule",
                                         "change": {"actions": ["update"], "before": rule, "after": changed}})
        case["values"]["root_module"]["resources"].append(
            {"address": RULE, "type": "aws_cloudwatch_event_rule", "values": deepcopy(changed)})
        with self.assertRaises(rm.ManifestError):
            job_launchers.verify(**case)

    def test_promotion_readback_requires_the_exact_in_place_update(self):
        # A matching final policy cannot establish how it was authorized.
        for mutation in ("replacement", "different address", "missing update"):
            case = self.promotion(observed=True)
            changes = case["resource_changes"]
            if mutation == "replacement":
                changes[1]["change"]["actions"] = ["delete", "create"]
            elif mutation == "different address":
                changes[1]["address"] = LAUNCHER.replace('["report"]', '["other"]')
            else:
                changes.pop()
            with self.subTest(mutation=mutation), self.assertRaises(rm.ManifestError):
                job_launchers.verify(**case)

    def test_promotion_readback_requires_the_parent_role_even_with_a_correct_grant(self):
        case = self.promotion(observed=True)
        case["values"]["root_module"]["resources"].pop(0)
        with self.assertRaises(rm.ManifestError):
            job_launchers.verify(**case)

    def test_promotion_readback_cannot_rename_both_copies_of_the_approved_policy(self):
        case = self.promotion(observed=True)
        role, grant = case["values"]["root_module"]["resources"]
        role["values"]["inline_policy"][0]["name"] = grant["values"]["name"] = "another-policy"
        with self.assertRaises(rm.ManifestError):
            job_launchers.verify(**case)

    def test_promotion_readback_must_match_the_reviewed_launcher_role(self):
        for field, value in (
            ("unique_id", "AROA20000000000000000"),
            ("permissions_boundary", "arn:aws:iam::123456789012:policy/application-runtime/other-boundary"),
            ("assume_role_policy", json.dumps({"Version": "2012-10-17", "Statement": [{
                "Effect": "Allow", "Action": "sts:AssumeRole", "Principal": {
                    "AWS": "arn:aws:iam::123456789012:role/other-broker"}}]})),
            ("managed_policy_arns", ["arn:aws:iam::123456789012:policy/other"]),
        ):
            case = self.promotion(observed=True)
            role = case["values"]["root_module"]["resources"][0]["values"]
            self.assertNotEqual(role[field], value)
            role[field] = value
            with self.subTest(field=field), self.assertRaises(rm.ManifestError):
                job_launchers.verify(**case)

    def test_promotion_output_cannot_hide_a_missing_write_or_wrong_revision(self):
        for revision in ("17", "19"):
            case = self.promotion(observed=True)
            role, grant = case["values"]["root_module"]["resources"]
            policy = grant["values"]["policy"].replace("report:18", "report:" + revision)
            grant["values"]["policy"] = role["values"]["inline_policy"][0]["policy"] = policy
            with self.subTest(revision=revision), self.assertRaisesRegex(rm.ManifestError, "LAUNCHER_POLICY_CHANGED"):
                job_launchers.verify(**case)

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

mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }

  mock_data "aws_ssoadmin_instances" {
    defaults = {
      arns               = ["arn:aws:sso:::instance/ssoins-0123456789abcdef"]
      identity_store_ids = ["d-0123456789"]
    }
  }
}

variables {
  identity_center_workloads = {
    dev     = { account_id = "111111111111", primary_region = "us-east-1" }
    staging = { account_id = "222222222222", primary_region = "us-east-1" }
    prod    = { account_id = "333333333333", primary_region = "us-east-1" }
  }
  identity_center_secops = { account_id = "444444444444" }
}

run "default_root_access_is_unchanged" {
  command = plan

  assert {
    condition = (
      toset(keys(output.workload_permission_set_arns)) == toset(["dev", "staging", "prod"]) &&
      alltrue([for permissions in values(output.workload_permission_set_arns) : toset(keys(permissions)) == toset(["secops-operator"])]) &&
      toset(keys(output.secops_permission_set_arns)) == toset(["secops-administrator"])
    )
    error_message = "The default must preserve existing workload Operator and security-operations Administrator access."
  }
}

run "enable_workload_administration" {
  command = plan

  variables {
    enable_account_admin = true
  }

  assert {
    condition = (
      toset(keys(output.workload_permission_set_arns)) == toset(["dev", "staging", "prod"]) &&
      alltrue([for permissions in values(output.workload_permission_set_arns) : toset(keys(permissions)) == toset(["secops-operator", "account-administrator"])]) &&
      toset(keys(output.secops_permission_set_arns)) == toset(["secops-administrator"])
    )
    error_message = "Opt-in must add administration to each configured workload without changing security-operations access."
  }
}

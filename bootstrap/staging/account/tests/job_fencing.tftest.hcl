mock_provider "aws" {
  mock_data "aws_iam_policy_document" { defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" } }
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_partition" { defaults = { partition = "aws", dns_suffix = "amazonaws.com" } }
  mock_data "aws_region" { defaults = { region = "us-east-1" } }
}
variables {
  cloud_name          = "unit"
  environment         = "staging"
  primary_region      = "us-east-1"
  enable_github_oidc  = true
  owner_github        = "example"
  repo_github         = "platform"
  tf_state_bucket_arn = "arn:aws:s3:::unit-foundation-state"
}
override_resource {
  target          = module.platform_github_iam[0].aws_iam_openid_connect_provider.github
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
}
override_resource {
  target          = module.release_coordination[0].aws_iam_role.job_fencing["inspect"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/job-fencing/unit-staging-job-fencing-inspect" }
}
override_resource {
  target          = module.release_coordination[0].aws_iam_role.job_fencing["fence"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/job-fencing/unit-staging-job-fencing-fence" }
}
override_resource {
  target          = module.release_coordination[0].aws_iam_role.job_fencing["publish"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/job-fencing/unit-staging-job-fencing-publish" }
}
run "optional_fencing_wiring" {
  command = plan
  variables { release_coordination = {
    github                  = { repository = "example/platform", environment = "dev-coordinator" }
    administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    job_fencing = {
      github                       = { repository = "example/platform", inspection_environment = "fencing:inspect", fencing_environment = "fencing:install", publication_environment = "fencing:publish" }
      writer_role_arns             = ["arn:aws:iam::123456789012:role/unit-dev-github-apply-role"]
      retained_authority_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
      capture_applications         = []
  } } }
  assert {
    condition     = output.job_fencing.github.fencing_environment == "fencing:install" && output.job_fencing.writer_role_arns == toset(["arn:aws:iam::123456789012:role/unit-dev-github-apply-role"])
    error_message = "Account bootstrap must forward the exact fencing registration."
  }
}
run "no_fencing_by_default" {
  command = plan
  assert {
    condition     = output.job_fencing == null
    error_message = "Legacy account roots must not create a fencing identity."
  }
}
run "foundation_subject_cannot_be_fencer" {
  command = plan
  variables { release_coordination = {
    github                  = { repository = "example/platform", environment = "dev-coordinator" }
    administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    job_fencing = {
      github                       = { repository = "example/platform", inspection_environment = "fencing:inspect", fencing_environment = "staging-plan", publication_environment = "fencing:publish" }
      writer_role_arns             = ["arn:aws:iam::123456789012:role/unit-dev-github-apply-role"]
      retained_authority_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
      capture_applications         = []
  } } }
  expect_failures = [var.release_coordination]
}

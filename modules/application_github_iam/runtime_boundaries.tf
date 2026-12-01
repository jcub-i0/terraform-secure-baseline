# These documents come from protected account-bootstrap configuration, never
# application state or ordinary application CI. Use aws_iam_policy_document in
# the calling configuration to describe each independently approved ceiling.
data "aws_iam_policy_document" "runtime_boundary" {
  for_each = var.runtime_roles

  source_policy_documents = [each.value.boundary_policy_json]
}

resource "aws_iam_policy" "runtime_boundary" {
  for_each = var.runtime_roles

  name   = "${each.key}-boundary"
  path   = "/application-runtime/"
  policy = data.aws_iam_policy_document.runtime_boundary[each.key].json
  tags   = local.tags
}

locals {
  runtime_enabled = length(var.runtime_roles) > 0
  runtime_role_arns = {
    for name in keys(var.runtime_roles) :
    name => "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${name}"
  }
  # Derive these exact ARNs so bootstrap does not need application-state outputs.
  runtime_boundary_arns = {
    for name in keys(var.runtime_roles) :
    name => "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:policy/application-runtime/${name}-boundary"
  }
  runtime_pass_services = {
    for name in keys(var.runtime_roles) : name => (
      name == "${var.name_prefix}-job-broker-execution" ? "lambda.amazonaws.com" :
      endswith(name, "-scheduler-execution") ? "scheduler.amazonaws.com" :
      endswith(name, "-ecs-execution") || endswith(name, "-ecs-task") ? "ecs-tasks.amazonaws.com" : null
    )
  }
}

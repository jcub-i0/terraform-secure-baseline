output "plan_role_github_arn" {
  description = "ARN of the GitHub OIDC Terraform plan role"
  value       = aws_iam_role.github_plan.arn
}

output "apply_role_github_arn" {
  description = "ARN of the GitHub OIDC Terraform apply role"
  value = (
    var.enable_apply_role_github
    ? aws_iam_role.github_apply[0].arn
    : null
  )
}

output "image_publisher_role_github_arn" {
  description = "ARN of the GitHub OIDC image publisher role"
  value = (
    var.enable_image_publisher_role_github
    ? aws_iam_role.github_image_publisher[0].arn
    : null
  )
}

output "oidc_provider_arn" {
  description = "Account-owned GitHub OIDC provider for additional protected deployment identities."
  value       = aws_iam_openid_connect_provider.github.arn
}

output "foundation_retirement" {
  description = "Optional protected foundation executor. This identity grants no lifecycle approval or proof of quiescence."
  value = var.foundation_retirement == null ? null : {
    role_arn                 = aws_iam_role.foundation_retirement[0].arn
    permissions_boundary_arn = aws_iam_policy.foundation_retirement_boundary[0].arn
    github_environment       = var.foundation_retirement.github_environment
    state_object_arn         = local.retirement_state_arn
    lock_object_arn          = local.retirement_lock_arn
  }
}

output "foundation_retirement_plan" {
  description = "Optional foundation retirement planner with exact backend locking and no teardown permission."
  value       = try(aws_iam_role.foundation_retirement_plan[0].arn, null)
}

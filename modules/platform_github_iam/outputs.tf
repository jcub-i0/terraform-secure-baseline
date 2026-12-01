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
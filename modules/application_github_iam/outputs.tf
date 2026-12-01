output "roles" {
  description = "Protected Plan/Apply role ARNs; configure the dedicated backend's access with these same identities."
  value = {
    plan_role_arn  = aws_iam_role.deployment["plan"].arn
    apply_role_arn = aws_iam_role.deployment["apply"].arn
  }
}

output "permissions_boundary_arns" {
  description = "Account-owned ceilings for backend IO and any configured broker infrastructure grants."
  value       = { for mode, policy in aws_iam_policy.deployment : mode => policy.arn }
}
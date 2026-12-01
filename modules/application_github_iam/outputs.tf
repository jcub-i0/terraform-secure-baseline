output "roles" {
  description = "Protected Plan/Apply role ARNs; configure the dedicated backend's access with these same identities."
  value = {
    plan_role_arn  = aws_iam_role.deployment["plan"].arn
    apply_role_arn = aws_iam_role.deployment["apply"].arn
  }
}

output "permissions_boundary_arns" {
  description = "Account-owned ceilings for the protected deployment roles."
  value       = { for mode, role in aws_iam_role.deployment : mode => role.permissions_boundary }
}

output "runtime_permissions_boundary_arns" {
  description = "Account-owned runtime ceilings, keyed by the exact role name used by application modules."
  value       = { for name, policy in aws_iam_policy.runtime_boundary : name => policy.arn }
}

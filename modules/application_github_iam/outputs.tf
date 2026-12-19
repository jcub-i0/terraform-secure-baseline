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

output "retirement_role_arn" {
  description = "Optional separate application retirement executor. Configure matching backend access before use; this output authorizes no lifecycle operation."
  value       = try(aws_iam_role.retirement[0].arn, null)
}

output "retirement_permissions_boundary_arn" {
  description = "Retirement ceiling. Protected deployments use a dedicated removal-only boundary."
  value       = try(aws_iam_role.retirement[0].permissions_boundary, null)
}

output "retirement_plan_role_arn" {
  description = "Optional retirement planner; read access plus exact backend locking, with no execution authority."
  value       = try(aws_iam_role.retirement_plan[0].arn, null)
}

output "protected_role_arns" {
  description = "Additional protected execution roles keyed by responsibility. Only Release needs application backend access."
  value       = { for key, role in aws_iam_role.protected : key => role.arn }
}

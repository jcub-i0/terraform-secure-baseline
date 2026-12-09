output "plan_role_github_arn" {
  description = "ARN of the GitHub OIDC Terraform plan role"
  value       = try(module.platform_github_iam[0].plan_role_github_arn, null)
}

output "apply_role_github_arn" {
  description = "ARN of the GitHub OIDC Terraform apply role"
  value       = try(module.platform_github_iam[0].apply_role_github_arn, null)
}

output "image_publisher_role_github_arn" {
  description = "ARN of the GitHub OIDC image publisher role"
  value       = try(module.platform_github_iam[0].image_publisher_role_github_arn, null)
}

output "application_deployment_roles" {
  description = "Protected application deployment role ARNs, keyed by application."
  value = {
    for application, deployment in module.application_github_iam :
    application => deployment.roles
  }
}

output "application_runtime_permissions_boundary_arns" {
  description = "Account-owned runtime boundaries, keyed by application and exact runtime role name."
  value = {
    for application, deployment in module.application_github_iam :
    application => deployment.runtime_permissions_boundary_arns
  }
}

output "release_coordination" {
  description = "Protected coordinator references; null when not configured."
  value       = length(module.release_coordination) == 0 ? null : module.release_coordination[0].coordination
}

output "release_plan_artifacts" {
  description = "Protected plan storage and scoped transport roles; null when not configured."
  value       = length(module.release_coordination) == 0 ? null : module.release_coordination[0].artifacts
}

output "release_operator" {
  description = "Optional protected release operator identity and evidence prefix."
  value       = length(module.release_coordination) == 0 ? null : module.release_coordination[0].operator
}

output "broker_artifact_publishers" {
  description = "Optional protected broker publication/promotion references."
  value       = length(module.release_coordination) == 0 ? {} : module.release_coordination[0].broker_artifacts
}

output "job_admission_controllers" {
  description = "Optional protected job-admission controller references."
  value       = length(module.release_coordination) == 0 ? {} : module.release_coordination[0].job_admission_controllers
}

output "job_recovery" {
  description = "Optional protected job recovery identities and evidence prefixes."
  value       = length(module.release_coordination) == 0 ? {} : module.release_coordination[0].job_recovery
}

output "job_fencing" {
  description = "Protected fencing and evidence references; no runtime activation or fence installation."
  value       = try(module.release_coordination[0].job_fencing, null)
}

output "application_retirement_roles" {
  description = "Optional application retirement executors and their ceilings; lifecycle execution still requires protected coordination."
  value = {
    for application, deployment in module.application_github_iam : application => {
      role_arn                 = deployment.retirement_role_arn
      permissions_boundary_arn = deployment.retirement_permissions_boundary_arn
    } if var.application_deployments[application].retirement_environment != null
  }
}

output "foundation_retirement" {
  description = "Optional foundation retirement executor and isolated transport. No lifecycle operation or runtime activation is authorized by these references."
  value = var.foundation_retirement == null || !var.enable_github_oidc ? null : {
    executor  = module.platform_github_iam[0].foundation_retirement
    artifacts = var.release_coordination == null ? null : module.release_coordination[0].foundation_retirement_artifacts
  }
}

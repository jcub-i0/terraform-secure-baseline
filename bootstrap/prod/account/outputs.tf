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

output "application_protected_role_arns" {
  description = "Opt-in Security, Release and Promotion roles by application."
  value = {
    for application, deployment in module.application_github_iam :
    application => deployment.protected_role_arns if var.application_deployments[application].protected_deployment != null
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
      plan_role_arn            = deployment.retirement_plan_role_arn
      permissions_boundary_arn = deployment.retirement_permissions_boundary_arn
    } if var.application_deployments[application].retirement_environment != null
  }
}

output "foundation_retirement" {
  description = "Optional foundation retirement executor and isolated transport. No lifecycle operation or runtime activation is authorized by these references."
  value = var.foundation_retirement == null || !var.enable_github_oidc ? null : {
    executor         = module.platform_github_iam[0].foundation_retirement
    planner_role_arn = module.platform_github_iam[0].foundation_retirement_plan
    artifacts        = var.release_coordination == null ? null : module.release_coordination[0].foundation_retirement_artifacts
  }
}

output "application_retirement_artifacts" {
  description = "Optional protected application retirement transport references."
  value       = try(module.release_coordination[0].application_retirement_artifacts, {})

  precondition {
    condition     = length(distinct(local.lifecycle_plan_subjects)) == length(local.lifecycle_plan_subjects) && length(setintersection(toset(local.lifecycle_plan_subjects), toset(local.lifecycle_other_subjects))) == 0
    error_message = "Retirement planners require distinct protected subjects, separate from deployment and operational authorities."
  }

  precondition {
    condition = length(local.lifecycle_application_authorities) == 0 ? true : (try(var.release_coordination.job_fencing, null) == null ? false : (
      length(setsubtract(toset(local.lifecycle_application_authorities), var.release_coordination.job_fencing.retained_authority_role_arns)) == 0 &&
      length(setintersection(toset(local.lifecycle_application_authorities), setunion(var.release_coordination.job_fencing.writer_role_arns, var.release_coordination.administrator_role_arns))) == 0
    ))

    error_message = "Application retirement planners and transports must be retained outside fenced writers and bootstrap administrators."
  }
}

output "access_recovery_role_arn" {
  description = "ARN of the retained access recovery role, or null when disabled."
  value       = try(module.access_recovery[0].role_arn, null)
}
output "role_arn" {
  description = "ARN of the retained access recovery role."
  value       = aws_iam_role.recovery.arn
}

output "role_name" {
  description = "Name of the retained access recovery role."
  value       = aws_iam_role.recovery.name
}
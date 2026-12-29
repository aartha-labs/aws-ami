output "build_role_arn" {
  description = "Set as the AWS_BUILD_ROLE_ARN repository variable."
  value       = aws_iam_role.build.arn
}

output "publish_role_arn" {
  description = "Set as the AWS_PUBLISH_ROLE_ARN repository variable."
  value       = aws_iam_role.publish.arn
}

output "prune_role_arn" {
  description = "Set as the AWS_PRUNE_ROLE_ARN repository variable."
  value       = aws_iam_role.prune.arn
}

output "regions" {
  value = local.regions
}

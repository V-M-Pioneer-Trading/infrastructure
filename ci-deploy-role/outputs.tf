output "github_ssm_deploy_role_arn" {
  description = "IAM role ARN every service repo's CI workflow assumes to trigger its SSM bootstrap document."
  value       = aws_iam_role.github_ssm_deploy.arn
}

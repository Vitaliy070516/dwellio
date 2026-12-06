output "state_bucket" {
  description = "Вписати в terraform/envs/prod/backend.hcl"
  value       = aws_s3_bucket.state.id
}

output "deployer_role_arn" {
  description = "role_arn для профілю dwellio-tf у ~/.aws/config (source_profile = dwellio-owner)"
  value       = aws_iam_role.deployer.arn
}

output "permissions_boundary_arn" {
  description = "Boundary, без якого Terraform не може створити жодної ролі"
  value       = aws_iam_policy.workload_boundary.arn
}

output "ci_github_role_arn" {
  description = "GitHub → Settings → Variables: AWS_DEPLOY_ROLE_ARN"
  value       = aws_iam_role.ci_github.arn
}

output "ci_gitlab_role_arn" {
  description = "GitLab → Settings → CI/CD → Variables: AWS_DEPLOY_ROLE_ARN (null без gitlab_project_path)"
  value       = one(aws_iam_role.ci_gitlab[*].arn)
}

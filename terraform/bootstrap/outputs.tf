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

output "public_ip" {
  description = "Elastic IP сервера (A-запис домену)"
  value       = module.ec2.public_ip
}

output "app_domain" {
  description = "Домен без реєстрації: sslip.io резолвить a-b-c-d.sslip.io в IP a.b.c.d (APP_DOMAIN для TLS у Caddy)"
  value       = "${replace(module.ec2.public_ip, ".", "-")}.sslip.io"
}

output "instance_id" {
  description = "Для `aws ssm start-session --target <id>`"
  value       = module.ec2.instance_id
}

output "backup_bucket" {
  value = module.s3_backup.bucket_name
}

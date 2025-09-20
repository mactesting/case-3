output "alb_dns_name"       { value = aws_lb.alb.dns_name }
output "public_app_url"     { value = "http://${aws_lb.alb.dns_name}" }
output "failover_backup_ip" { value = aws_instance.backup.public_ip }
# output "route53_record"     { value = var.app_domain_name }

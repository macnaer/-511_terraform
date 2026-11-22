output "instance_id" {
  description = "IDs of the EC2 instances"
  value       = module.demo_server.instance_id
}

output "public_ip" {
  description = "Public IPs of the EC2 instances"
  value       = module.demo_server.public_ip
}

output "private_ip" {
  description = "Private IPs of the EC2 instances"
  value       = module.demo_server.private_ip
}

output "security_group_id" {
  description = "ID of the security group"
  value       = module.demo_server.security_group_id
}

output "alb_dns_name" {
  description = "Public DNS name of the application load balancer"
  value       = module.alb_web.alb_dns_name
}

output "alb_url" {
  description = "HTTP URL of the application load balancer"
  value       = module.alb_web.alb_url
}

output "alb_instance_ids" {
  description = "IDs of the two EC2 instances registered with the ALB"
  value       = module.alb_web.instance_ids
}

output "alb_instance_private_ips" {
  description = "Private IP addresses of the two ALB web instances"
  value       = module.alb_web.instance_private_ips
}

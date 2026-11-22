output "alb_dns_name" {
  description = "Public DNS name of the application load balancer"
  value       = aws_lb.this.dns_name
}

output "alb_url" {
  description = "HTTP URL of the application load balancer"
  value       = "http://${aws_lb.this.dns_name}"
}

output "alb_arn" {
  description = "ARN of the application load balancer"
  value       = aws_lb.this.arn
}

output "target_group_arn" {
  description = "ARN of the web server target group"
  value       = aws_lb_target_group.web.arn
}

output "instance_ids" {
  description = "IDs of the two Ubuntu web instances"
  value       = aws_instance.web[*].id
}

output "instance_private_ips" {
  description = "Private IP addresses of the two web instances"
  value       = aws_instance.web[*].private_ip
}

output "instance_public_ips" {
  description = "Public IP addresses of the two web instances"
  value       = aws_instance.web[*].public_ip
}

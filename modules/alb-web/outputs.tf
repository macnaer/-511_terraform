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

output "asg_name" {
  description = "Name of the auto scaling group running the web instances"
  value       = aws_autoscaling_group.web.name
}

output "asg_arn" {
  description = "ARN of the auto scaling group running the web instances"
  value       = aws_autoscaling_group.web.arn
}

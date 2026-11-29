variable "vpc_id" {
  description = "ID of the VPC where the ALB and web instances are created"
  type        = string
}

variable "subnet_ids" {
  description = "Public subnet IDs in at least two Availability Zones"
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) >= 2
    error_message = "Provide at least two public subnet IDs in different Availability Zones."
  }
}

variable "key_name" {
  description = "Name of the existing EC2 key pair used for SSH access"
  type        = string
}

variable "ssh_cidr_blocks" {
  description = "IPv4 CIDR ranges allowed to SSH to the web instances"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "instance_type" {
  description = "EC2 instance type for the two Ubuntu web servers"
  type        = string
  default     = "t3.micro"
}

variable "root_volume_size" {
  description = "Root EBS volume size for each web instance in GiB"
  type        = number
  default     = 8
}

variable "name_prefix" {
  description = "Prefix used in resource names and Name tags"
  type        = string
  default     = "alb-web"

  validation {
    condition     = length(var.name_prefix) >= 1 && length(var.name_prefix) <= 20
    error_message = "The name prefix must contain between 1 and 20 characters."
  }
}

variable "tags" {
  description = "Common tags applied to taggable module resources"
  type        = map(string)
  default     = {}
}

variable "asg_min_size" {
  description = "Minimum number of web instances kept running by the auto scaling group"
  type        = number
  default     = 2

  validation {
    condition     = var.asg_min_size >= 0
    error_message = "asg_min_size must be zero or greater."
  }
}

variable "asg_max_size" {
  description = "Maximum number of web instances the auto scaling group may grow to"
  type        = number
  default     = 4

  validation {
    condition     = var.asg_max_size >= 1
    error_message = "asg_max_size must be at least 1."
  }
}

variable "asg_desired_capacity" {
  description = "Number of web instances the auto scaling group starts with"
  type        = number
  default     = 2
}

variable "asg_cpu_target" {
  description = "Target average CPU utilization in percent for the target tracking scaling policy"
  type        = number
  default     = 10

  validation {
    condition     = var.asg_cpu_target > 0 && var.asg_cpu_target <= 100
    error_message = "asg_cpu_target must be greater than 0 and at most 100."
  }
}

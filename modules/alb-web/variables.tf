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

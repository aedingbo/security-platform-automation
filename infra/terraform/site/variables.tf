variable "region" {
  description = "AWS region for the lab site."
  type        = string
  default     = "us-east-2"
}

variable "aws_profile" {
  description = "AWS CLI profile used for local runs (IAM Identity Center SSO)."
  type        = string
  default     = "lab"
}

variable "site_name" {
  description = "Short site name, used as a prefix for resource names."
  type        = string
  default     = "SITE01"
}

variable "vpc_cidr" {
  description = "Address range for the whole site network."
  type        = string
  default     = "10.20.0.0/16"
}

variable "servers_subnet_cidr" {
  description = "Address range for the servers subnet."
  type        = string
  default     = "10.20.1.0/24"
}

variable "windows_servers" {
  description = "Windows servers in the site: computer name => fixed private IP and role."
  type = map(object({
    private_ip = string
    role       = string
  }))
  default = {
    "SITE01-DC01" = {
      private_ip = "10.20.1.10"
      role       = "domain-controller"
    }
    "SITE01-VMS01" = {
      private_ip = "10.20.1.11"
      role       = "video-management"
    }
    "SITE01-MGMT01" = {
      private_ip = "10.20.1.12"
      role       = "management"
    }
  }
}

variable "ami_id" {
  description = "Windows Server 2022 Core Base AMI. Same pinned image as BL-01."
  type        = string
  default     = "ami-0447aaca3dcfa1102"
}

variable "instance_type" {
  description = "Instance size for each Windows server."
  type        = string
  default     = "t3.medium"
}

variable "key_name" {
  description = "Existing EC2 key pair used to decrypt the Administrator password."
  type        = string
  default     = "lab-windows-key"
}

variable "linux_instance_type" {
  description = "Security stack host. m7i.large (2 vCPU, 8 GB): the stack uses about 1.5 CPUs all the time, so a fixed-performance size is cheaper than a burstable t3.large."
  type        = string
  default     = "m7i.large"
}

variable "linux_private_ip" {
  description = "Fixed private IP of the security stack host."
  type        = string
  default     = "10.20.1.20"
}

variable "self_destruct_hours" {
  description = "Cost guardrail: each server shuts itself down (and is terminated) after this many hours."
  type        = number
  default     = 4
}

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

variable "server_name" {
  description = "Computer name and Name tag for the server."
  type        = string
  default     = "SITE01-WIN01"
}

variable "ami_id" {
  description = "Windows Server 2022 Core Base AMI. Pinned to the same image used in the manual runbook so both runs start from identical software."
  type        = string
  default     = "ami-0447aaca3dcfa1102"
}

variable "instance_type" {
  description = "Instance size. Matches the manual runbook."
  type        = string
  default     = "t3.medium"
}

variable "key_name" {
  description = "Existing EC2 key pair used to decrypt the Administrator password."
  type        = string
  default     = "lab-windows-key"
}

variable "self_destruct_hours" {
  description = "Cost guardrail: the server shuts itself down (and is terminated) after this many hours."
  type        = number
  default     = 4
}

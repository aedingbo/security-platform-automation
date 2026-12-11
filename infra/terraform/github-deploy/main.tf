# GitHub Actions -> AWS without stored keys (step 14).
#
# GitHub's OIDC provider issues each workflow run a short-lived signed token. AWS trusts it only for this
# repository's "lab-site" environment, and swaps it for 1-hour credentials of the deploy role below.
# Nothing secret is stored in GitHub.
#
# Kept separate from the site: the site is created and destroyed every session, this identity setup isn't.
# IAM only, so it costs nothing to leave in place.

terraform {
  required_version = ">= 1.9"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

variable "region" {
  type    = string
  default = "us-east-2"
}

variable "aws_profile" {
  type    = string
  default = "lab"
}

variable "github_repository" {
  # GitHub's immutable subject format: owner@owner_id/name@repo_id. The numeric IDs never change, so a
  # renamed or re-registered account or repo with the same name cannot reuse this trust.
  # Check the current prefix with: gh api repos/OWNER/REPO/actions/oidc/customization/sub
  description = "Repository allowed to deploy, as it appears in the OIDC token's sub claim"
  type        = string
  default     = "aedingbo@55339855/security-platform-automation@1480379598"
}

provider "aws" {
  region  = var.region
  profile = var.aws_profile
  default_tags {
    tags = { Project = "security-platform-automation", ManagedBy = "terraform" }
  }
}

data "aws_caller_identity" "current" {}

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

resource "aws_iam_role" "deploy" {
  name        = "github-deploy-lab-site"
  description = "Assumed by GitHub Actions (lab-site environment only) to deploy the integration service"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          # Only jobs in this repo that run in the "lab-site" environment: not forks, not other workflows.
          "token.actions.githubusercontent.com:sub" = "repo:${var.github_repository}:environment:lab-site"
        }
      }
    }]
  })
  max_session_duration = 3600
}

# Least privilege: upload a release, find the site, and run commands on the security host only.
resource "aws_iam_role_policy" "deploy" {
  name = "deploy-integration-service"
  role = aws_iam_role.deploy.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "UploadReleases"
        Effect   = "Allow"
        Action   = "s3:PutObject"
        Resource = "arn:aws:s3:::site01-packages-*/site/releases/*"
      },
      {
        Sid      = "FindTheSite"
        Effect   = "Allow"
        Action   = ["s3:ListAllMyBuckets", "ec2:DescribeInstances", "ssm:GetCommandInvocation"]
        Resource = "*"
      },
      {
        Sid      = "RunShellDocument"
        Effect   = "Allow"
        Action   = "ssm:SendCommand"
        Resource = "arn:aws:ssm:${var.region}::document/AWS-RunShellScript"
      },
      {
        Sid      = "OnTheSecurityHostOnly"
        Effect   = "Allow"
        Action   = "ssm:SendCommand"
        Resource = "arn:aws:ec2:${var.region}:${data.aws_caller_identity.current.account_id}:instance/*"
        Condition = {
          StringEquals = { "ssm:resourceTag/Role" = "security-stack" }
        }
      },
    ]
  })
}

output "deploy_role_arn" {
  value = aws_iam_role.deploy.arn
}

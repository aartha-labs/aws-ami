terraform {
  required_version = "~> 1.14.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  backend "remote" {
    organization = "gitsnap"

    workspaces {
      name = "aws-ami-ci"
    }
  }
}

provider "aws" {
  region = var.build_region

  default_tags {
    tags = {
      "sprintr:stack" = "aws-ami-ci"
    }
  }
}

data "aws_caller_identity" "current" {}

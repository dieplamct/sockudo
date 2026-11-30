terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  # Optional: store Terraform state remotely in S3 instead of local disk.
  backend "s3" {
     bucket       = "opswiz-infra"
     key          = "terraform/sockudo/ecs/terraform.tfstate"
     region       = "ap-southeast-1"
     use_lockfile = true
     encrypt      = false
  }
}

provider "aws" {
  region  = var.aws_region
  profile = try(var.aws_profile, null) != "" ? var.aws_profile : null

  default_tags {
    tags = merge(
      {
        ManagedBy = "terraform"
        Stack     = var.stack_name
        Service   = local.service_name
      },
      var.tags
    )
  }
}

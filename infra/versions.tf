# Production for the wedding site: one EC2 server running Caddy and wedding-server, and RDS
# for PostgreSQL 18, in us-east-1. design.md's Hosting section is the contract; README.md in
# this directory is the runbook that applies it.

terraform {
  required_version = "~> 1.13"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }

  # The state lives in an S3 bucket of its own, made once by hand (README.md, "Make the state
  # bucket"), encrypted at rest, versioned and locked with a lock file beside the state. It
  # holds no secret: every password is a write-only attribute (parameters.tf), so it reaches
  # RDS and Parameter Store and never the state. It does hold the account id, the instance id
  # and the database's endpoint, which are kept out of this public repository, so the bucket's
  # name, which holds the account id, is given at `tofu init` and written nowhere here.
  backend "s3" {
    key          = "wedding/prod.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = "us-east-1"

  default_tags {
    tags = {
      Project = "wedding"
    }
  }
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  region     = data.aws_region.current.region
}

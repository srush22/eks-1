terraform {
  required_version = ">= 1.6"
  required_providers {
    aws     = { source = "hashicorp/aws", version = "~> 5.70" }
    archive = { source = "hashicorp/archive", version = "~> 2.6" }
  }

  # Remote state with locking. Create the bucket/table once (see docs/setup-guide.md step B1), then uncomment.
  # backend "s3" {
  #   bucket         = "orders-platform-tfstate-<account-id>"
  #   key            = "orders-platform/terraform.tfstate"
  #   region         = "ap-south-1"
  #   dynamodb_table = "orders-platform-tflock"
  #   encrypt        = true
  # }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}

data "aws_caller_identity" "current" {}
data "aws_availability_zones" "available" { state = "available" }

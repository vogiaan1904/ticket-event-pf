terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
  backend "s3" {}
}

provider "aws" {
  region = var.aws_region
  default_tags {
    tags = {
      Project   = "ticketbottle"
      ManagedBy = "terraform"
      Env       = "foundation"
    }
  }
}

locals {
  tags = {
    Project   = "ticketbottle"
    ManagedBy = "terraform"
    Env       = "foundation"
  }
}

module "budget" {
  source             = "../../modules/budget"
  alert_email        = var.alert_email
  monthly_budget_usd = var.monthly_budget_usd
  tags               = local.tags
}

module "vpc" {
  source               = "../../modules/vpc"
  private_subnet_cidrs = var.private_subnet_cidrs
  dynamodb_table_arns  = [module.dynamodb.table_arn]
  tags                 = local.tags
}

locals {
  image_names = [
    "ticketbottle/user",
    "ticketbottle/event",
    "ticketbottle/payment",
    "ticketbottle/inventory",
    "ticketbottle/waitroom",
    "ticketbottle/order-api",
    "ticketbottle/order-consumer",
    "ticketbottle/gateway",
    "ticketbottle/outbox-relay",
    "ticketbottle/user-migrate",
    "ticketbottle/event-migrate",
    "ticketbottle/payment-migrate",
    "ticketbottle/payment-events",
  ]
}

module "ecr" {
  source      = "../../modules/ecr"
  image_names = local.image_names
  tags        = local.tags
}

module "dynamodb" {
  source = "../../modules/dynamodb"
  tags   = local.tags
}

module "iam_ci" {
  source      = "../../modules/iam-ci"
  github_repo = var.github_repo
  tags        = local.tags
}
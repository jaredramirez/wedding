# `tofu test` in infra/: a plan of the whole configuration against mocked providers, offline,
# with no AWS account and no credentials. It evaluates what `tofu validate` does not: every
# precondition, such as the security groups' description characters (network.tf), every
# variable's validation, and cloud-init's templates.
mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{}" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "000000000000" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_region" {
    defaults = { region = "us-east-1" }
  }
  mock_resource "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:us-east-1:000000000000:wedding-alerts" }
  }
}

variables {
  email_from  = "Names <hello@wedding.jaredramirez.omg.lol>"
  alert_email = "owner@example.com"
}

run "plan" {
  command = plan

  # EC2 takes at most 16 KB of user data.
  assert {
    condition     = length(aws_instance.server.user_data_base64) <= 16384
    error_message = "The server's user data is over EC2's 16 KB."
  }
}

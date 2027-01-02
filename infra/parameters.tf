# Production's settings in Parameter Store, under the names `src/aws.zig` reads
# (`aws.production.parameters`), which `wedding-release sync-env` turns into the two env files.
# Standard parameters, free; the secrets are SecureStrings under the account's default key for
# Parameter Store, `alias/aws/ssm`, also free.
#
# Every secret is generated here as an ephemeral value and written through a write-only
# attribute (`value_wo`, and `password_wo` on the database), so it reaches Parameter Store and
# RDS and never the state or a plan. A write-only value is sent only when its version changes,
# so each apply after the first leaves the secrets alone; raising a version in
# `local.secret_versions` makes a new one. The owner password's version is shared with the
# database (database.tf), so RDS and its parameter always change together. README.md,
# "Rotating a password", gives the order for the app role's, which has a gap a deploy closes.
#
# The Resend API key is not here: it is not generated, and keeping it out of OpenTofu keeps it
# out of every file and command line but the one that stores it (README.md, "Fill in Resend's
# key"). Until it is stored, sync-env refuses it as missing and the first deploy stops there.

locals {
  secret_versions = {
    owner_password = 1
    app_password   = 1
    query_password = 1
    secret_key     = 1
  }
}

# 40 letters and digits: about 238 bits. RDS refuses `/`, `@`, `"` and spaces in a master
# password, and the env file refuses quotes, backslashes, backticks and dollar signs, so the
# passwords use neither set; `config.isPassword` takes 16 to 128 printable characters.
ephemeral "random_password" "owner" {
  length  = 40
  special = false
}

ephemeral "random_password" "app" {
  length  = 40
  special = false
}

ephemeral "random_password" "query" {
  length  = 40
  special = false
}

# 32 random bytes as 64 hex digits, the SECRET_KEY the server takes (at least 32 bytes).
ephemeral "random_bytes" "secret_key" {
  length = 32
}

resource "aws_ssm_parameter" "owner_password" {
  name             = "/wedding/prod/owner-password"
  description      = "The RDS master user's password, which only wedding-release migrate reads"
  type             = "SecureString"
  value_wo         = ephemeral.random_password.owner.result
  value_wo_version = local.secret_versions.owner_password

  # Written only once RDS has taken the same value: each run generates a new one, so a run that
  # wrote this parameter and then failed to make the database would leave them different.
  # README.md, "The first apply", says what to do when an apply fails between the two.
  depends_on = [aws_db_instance.main]
}

resource "aws_ssm_parameter" "app_password" {
  name             = "/wedding/prod/app-password"
  description      = "wedding_app's password, which migrate sets on the role"
  type             = "SecureString"
  value_wo         = ephemeral.random_password.app.result
  value_wo_version = local.secret_versions.app_password
}

resource "aws_ssm_parameter" "query_password" {
  name             = "/wedding/prod/query-password"
  description      = "wedding_query's password, which migrate sets on the role"
  type             = "SecureString"
  value_wo         = ephemeral.random_password.query.result
  value_wo_version = local.secret_versions.query_password
}

resource "aws_ssm_parameter" "secret_key" {
  name             = "/wedding/prod/secret-key"
  description      = "SECRET_KEY, which keys the login code hashes"
  type             = "SecureString"
  value_wo         = ephemeral.random_bytes.secret_key.hex
  value_wo_version = local.secret_versions.secret_key
}

resource "aws_ssm_parameter" "database_host" {
  name        = "/wedding/prod/database-host"
  description = "The RDS endpoint's host name"
  type        = "String"
  # RDS gives it in lowercase, as `aws.isHostName` and the tunnel's certificate check need.
  value = lower(aws_db_instance.main.address)
}

resource "aws_ssm_parameter" "email_from" {
  name        = "/wedding/prod/email-from"
  description = "EMAIL_FROM"
  type        = "String"
  value       = var.email_from
}

resource "aws_ssm_parameter" "email_daily_cap" {
  name        = "/wedding/prod/email-daily-cap"
  description = "EMAIL_DAILY_CAP"
  type        = "String"
  value       = tostring(var.email_daily_cap)
}

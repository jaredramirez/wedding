# What the owner chooses. Each is set in `prod.tfvars` (README.md, "The first apply"); none is
# a secret, and none has a default that would send mail or request a real certificate.

variable "email_from" {
  description = "EMAIL_FROM, such as `Names <hello@wedding.jaredramirez.omg.lol>`, on the domain Resend verified."
  type        = string

  validation {
    # The rule `config.zig` checks: one line, at most 320 bytes, no quote in a display name,
    # and no character the env file refuses. sync-env checks it again before writing it.
    condition     = length(var.email_from) <= 320 && can(regex("^[^\"'`$\\\\]+$", var.email_from))
    error_message = "email_from must be one line of at most 320 bytes with no quote, apostrophe, backtick, dollar sign or backslash."
  }
}

variable "email_daily_cap" {
  description = "EMAIL_DAILY_CAP: sends a day. More than 20; 100 is Resend's free daily quota."
  type        = number
  default     = 100

  validation {
    condition     = var.email_daily_cap > 20 && floor(var.email_daily_cap) == var.email_daily_cap
    error_message = "email_daily_cap must be a whole number above 20: the server keeps 20 sends for login codes and refuses a cap of 20 or below."
  }
}

variable "acme_ca" {
  description = "The ACME directory Caddy asks for its certificate. Let's Encrypt's staging service until the server set-up stops changing, then its production one."
  type        = string
  default     = "https://acme-staging-v02.api.letsencrypt.org/directory"

  validation {
    condition = contains([
      "https://acme-staging-v02.api.letsencrypt.org/directory",
      "https://acme-v02.api.letsencrypt.org/directory",
    ], var.acme_ca)
    error_message = "acme_ca must be Let's Encrypt's staging or production directory."
  }
}

variable "alert_email" {
  description = "Where the note that wedding-server restarted goes. AWS emails a confirmation link first."
  type        = string
}

variable "github_repository" {
  description = "The repository whose pushes to main may deploy, as owner/name."
  type        = string
  default     = "jaredramirez/wedding"
}

variable "create_github_oidc_provider" {
  description = "Whether to create GitHub's OIDC provider. An account holds one per URL: false when it already has one, which is then looked up."
  type        = bool
  default     = true
}

variable "availability_zones" {
  # Both zones must offer t3.micro and db.t4g.micro, or the apply fails when it reaches the
  # server or the database. Changing either zone after the first apply replaces the subnets,
  # and with them the server and the database, whose data would then come back only from a
  # snapshot; deletion protection stops that apply first.
  description = "The server's zone, where the database also runs, and a second one, since an RDS subnet group needs two."
  type        = list(string)
  default     = ["us-east-1a", "us-east-1b"]

  validation {
    condition     = length(var.availability_zones) == 2
    error_message = "availability_zones needs exactly two zones."
  }
}

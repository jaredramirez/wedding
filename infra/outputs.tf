# What the runbook reads after an apply. None is a secret; `tofu output` prints them. They
# hold the account id and addresses, so none goes into a commit, an issue or a pull request.

output "server_ip" {
  description = "The Elastic IP: the A record for wedding.jaredramirez.omg.lol"
  value       = aws_eip.server.public_ip
}

output "server_instance_id" {
  description = "The app server, for Session Manager and Run Command by hand"
  value       = aws_instance.server.id
}

output "releases_bucket" {
  description = "The repository secret RELEASES_BUCKET"
  value       = aws_s3_bucket.releases.bucket
}

output "deploy_role_arn" {
  description = "The repository secret AWS_DEPLOY_ROLE_ARN"
  value       = aws_iam_role.deploy.arn
}

output "alerts_topic_arn" {
  description = "The topic the restart notes go to"
  value       = aws_sns_topic.alerts.arn
}

output "database_identifier" {
  description = "The RDS instance, for snapshots and restores"
  value       = aws_db_instance.main.identifier
}

# What the operator's own AWS login needs for every `prod` command, as a policy document to
# attach to that user or role by hand (README.md, "The operator's access"). OpenTofu does not
# create it: the owner's login is his, not this configuration's.
data "aws_iam_policy_document" "operator" {
  # Finds the server by its Name tag; DescribeInstances takes no resource in IAM.
  statement {
    sid       = "FindTheServer"
    actions   = ["ec2:DescribeInstances"]
    resources = ["*"]
  }

  # A port-forwarding session, with this AWS-owned document only, through the instance tagged
  # wedding-server. By tag, so a rebuilt server needs no change to this policy.
  statement {
    sid       = "TunnelDocument"
    actions   = ["ssm:StartSession"]
    resources = ["arn:${local.partition}:ssm:${local.region}::document/AWS-StartPortForwardingSessionToRemoteHost"]
  }

  statement {
    sid       = "TunnelThroughTheServer"
    actions   = ["ssm:StartSession"]
    resources = ["arn:${local.partition}:ec2:${local.region}:${local.account_id}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/Name"
      values   = ["wedding-server"]
    }
  }

  # Its own sessions: opening their data channel, resuming and ending them. AWS's own
  # statement ("Additional sample IAM policies for Session Manager", examples 2 and 4): Session
  # Manager tags every session with `aws:ssmmessages:session-id`, the caller's `aws:userid`,
  # for an IAM user and a role session alike. A session's id starts with the user's or role
  # session's name, not its user id, so a resource pattern on the id would match nothing.
  statement {
    sid       = "OwnSessions"
    actions   = ["ssm:TerminateSession", "ssm:ResumeSession", "ssmmessages:OpenDataChannel"]
    resources = ["arn:${local.partition}:ssm:*:*:session/*"]
    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/aws:ssmmessages:session-id"
      values   = ["$${aws:userid}"]
    }
  }

  statement {
    sid       = "ListSessions"
    actions   = ["ssm:DescribeSessions"]
    resources = ["*"]
  }

  # The database's host and the two login roles' passwords, not the owner's password, the
  # secret key or Resend's key. GetParameters, which `wedding` calls, not GetParameter. This is
  # a convention and not a limit: the tunnel's document forwards to any host the server can
  # reach, the instance metadata service included, whose credentials are the server's role and
  # read every parameter. A custom document that fixes the host would close it; README.md,
  # "The operator's access", says so.
  statement {
    sid     = "ReadTheLoginParameters"
    actions = ["ssm:GetParameters"]
    resources = [
      aws_ssm_parameter.database_host.arn,
      aws_ssm_parameter.app_password.arn,
      aws_ssm_parameter.query_password.arn,
    ]
  }

  statement {
    sid       = "DecryptTheLoginPasswords"
    actions   = ["kms:Decrypt"]
    resources = ["arn:${local.partition}:kms:${local.region}:${local.account_id}:key/*"]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${local.region}.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:PARAMETER_ARN"
      values = [
        aws_ssm_parameter.app_password.arn,
        aws_ssm_parameter.query_password.arn,
      ]
    }
  }
}

output "operator_policy_json" {
  description = "The policy the operator's AWS login needs for the prod commands"
  value       = data.aws_iam_policy_document.operator.json
}

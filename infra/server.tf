# The app server: a t3.micro running Ubuntu 24.04, Caddy and wedding-server, set up by
# server/cloud-init.yaml at its first boot, with an Elastic IP the DNS A record points at.

# Canonical's current Ubuntu 24.04 image, from the parameter Canonical publishes. A newer image
# does not replace a running server (ignore_changes below); a rebuild takes the newest.
data "aws_ssm_parameter" "ubuntu" {
  name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}

# The network interface and its Elastic IP come first, so the server has its public address
# from its first boot, when cloud-init downloads what it installs. A rebuilt server takes the
# same interface and address once the old one is gone: two servers tagged wedding-server never
# run at once, which the operator's tunnel and the deploy require.
resource "aws_network_interface" "server" {
  subnet_id       = aws_subnet.public.id
  security_groups = [aws_security_group.server.id]
  description     = "wedding-server"

  tags = { Name = "wedding-server" }
}

resource "aws_eip" "server" {
  domain            = "vpc"
  network_interface = aws_network_interface.server.id

  tags = { Name = "wedding-server" }

  depends_on = [aws_internet_gateway.main]
}

locals {
  cloud_init = templatefile("${path.module}/server/cloud-init.yaml", {
    acme_ca                = var.acme_ca
    caddyfile              = file("${path.module}/server/Caddyfile")
    caddy_service          = file("${path.module}/server/caddy.service")
    wedding_server_service = file("${path.module}/server/wedding-server.service")
    wedding_failed_service = templatefile("${path.module}/server/wedding-failed@.service", {
      topic_arn = aws_sns_topic.alerts.arn
    })
    sysctl_conf = file("${path.module}/server/60-wedding.conf")
  })
}

resource "aws_instance" "server" {
  ami           = data.aws_ssm_parameter.ubuntu.insecure_value
  instance_type = "t3.micro"

  primary_network_interface {
    network_interface_id = aws_network_interface.server.id
  }

  iam_instance_profile = aws_iam_instance_profile.server.name
  # Compressed, since EC2 takes 16 KB of user data; cloud-init reads gzip. It holds no secret:
  # any local user can read it from the metadata service.
  user_data_base64 = base64gzip(local.cloud_init)
  # cloud-init runs once, at the first boot, so a changed set-up is a new server. The user
  # data is compared as the compressed bytes, so a later OpenTofu whose gzip writes the same
  # text differently shows a replacement of the server with no change to infra/server/; read
  # every plan, and pin OpenTofu's version (versions.tf) before upgrading it.
  user_data_replace_on_change = true

  # Instance metadata only with a session token, and only one network hop away, so nothing
  # in a container or behind a forwarded request can reach the role's credentials.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 8
    encrypted             = true
    delete_on_termination = true
  }

  # T3's default: the server may burst past its baseline, billed only if it does so for long.
  credit_specification {
    cpu_credits = "unlimited"
  }

  # `wedding` and the deploy find the server by this tag, and expect exactly one running.
  tags = { Name = "wedding-server" }

  # Booted only once it can reach the internet: its address, its route out and the egress
  # rules cloud-init's downloads need.
  depends_on = [
    aws_eip.server,
    aws_route_table_association.public,
    aws_vpc_security_group_egress_rule.server_https,
    aws_vpc_security_group_egress_rule.server_http,
  ]

  lifecycle {
    ignore_changes = [ami]
  }
}

# The server's role. What it may do, and why:
# - read its own parameters, /wedding/prod/*, decrypted, for `wedding-release sync-env`;
# - read releases from its bucket, for the deploy's download;
# - publish to the alert topic, when wedding-server restarts on its own;
# - be reached by Systems Manager, for Run Command (the deploy) and Session Manager (the
#   operator's tunnel and shell).
# No write anywhere but the topic. It cannot read any other parameter, secret or bucket, and
# the metadata service that hands out these credentials is closed to wedding-server and Caddy
# (server/wedding-server.service).
resource "aws_iam_role" "server" {
  name               = "wedding-server"
  description        = "The wedding site app server"
  assume_role_policy = data.aws_iam_policy_document.server_trust.json
}

data "aws_iam_policy_document" "server_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "server" {
  statement {
    sid       = "ReadOwnParameters"
    actions   = ["ssm:GetParameters"]
    resources = ["arn:${local.partition}:ssm:${local.region}:${local.account_id}:parameter/wedding/prod/*"]
  }

  # Parameter Store decrypts a SecureString with the account's key for it, alias/aws/ssm,
  # which names the parameter in its encryption context: only those under /wedding/prod/.
  statement {
    sid       = "DecryptOwnParameters"
    actions   = ["kms:Decrypt"]
    resources = ["arn:${local.partition}:kms:${local.region}:${local.account_id}:key/*"]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${local.region}.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "kms:EncryptionContext:PARAMETER_ARN"
      values   = ["arn:${local.partition}:ssm:${local.region}:${local.account_id}:parameter/wedding/prod/*"]
    }
  }

  statement {
    sid       = "ReadReleases"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.releases.arn}/releases/*"]
  }

  statement {
    sid       = "TellOwnerOfRestarts"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
  }

  # What the SSM agent needs for Run Command and Session Manager, and no more: the managed
  # policy AmazonSSMManagedInstanceCore would also let the server read every parameter in the
  # account. These actions take no resource but the agent's own instance.
  statement {
    sid = "SystemsManagerAgent"
    actions = [
      "ssm:UpdateInstanceInformation",
      "ssmmessages:CreateControlChannel",
      "ssmmessages:CreateDataChannel",
      "ssmmessages:OpenControlChannel",
      "ssmmessages:OpenDataChannel",
      "ec2messages:AcknowledgeMessage",
      "ec2messages:DeleteMessage",
      "ec2messages:FailMessage",
      "ec2messages:GetEndpoint",
      "ec2messages:GetMessages",
      "ec2messages:SendReply",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "server" {
  name   = "wedding-server"
  role   = aws_iam_role.server.id
  policy = data.aws_iam_policy_document.server.json
}

resource "aws_iam_instance_profile" "server" {
  name = "wedding-server"
  role = aws_iam_role.server.name
}

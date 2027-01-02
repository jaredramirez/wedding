# The role `.github/workflows/deploy.yml` assumes with GitHub's OIDC token: no access key is
# stored anywhere. Only a workflow run on this repository's main branch can assume it. What it
# may do, and why:
# - upload releases to the releases bucket, under releases/, and nothing else in S3;
# - run AWS-RunShellScript on the one app server, for the migrate and deploy jobs, and read
#   the commands' results;
# - find that server by its Name tag.
# It holds no parameter permission itself, opens no session, and touches neither IAM nor the
# network. But Run Command runs as root on the server, whose role reads every production
# parameter and whose network reaches the database: whoever can get a workflow run on main
# can do anything the server can. Branch protection on main is what guards it.

locals {
  github_oidc_url = "https://token.actions.githubusercontent.com"
}

resource "aws_iam_openid_connect_provider" "github" {
  count = var.create_github_oidc_provider ? 1 : 0

  url            = local.github_oidc_url
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.create_github_oidc_provider ? 0 : 1

  url = local.github_oidc_url
}

locals {
  github_oidc_arn = (var.create_github_oidc_provider
    ? aws_iam_openid_connect_provider.github[0].arn
  : data.aws_iam_openid_connect_provider.github[0].arn)
}

data "aws_iam_policy_document" "deploy_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    # A push to main, or a run started by hand on main. Pull requests, other branches, tags
    # and forks get other subjects and are refused.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repository}:ref:refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "deploy" {
  name                 = "wedding-deploy"
  description          = "GitHub Actions: deploy.yml on main"
  assume_role_policy   = data.aws_iam_policy_document.deploy_trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "deploy" {
  statement {
    sid       = "UploadReleases"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.releases.arn}/releases/*"]
  }

  # Run Command with this one AWS-owned document, on the instance tagged wedding-server and no
  # other. By tag, not by id, so a rebuilt server needs no change here. SendCommand needs both
  # resources allowed; the tag condition is in its own statement, since a document has no tag.
  statement {
    sid       = "RunCommandDocument"
    actions   = ["ssm:SendCommand"]
    resources = ["arn:${local.partition}:ssm:${local.region}::document/AWS-RunShellScript"]
  }

  statement {
    sid       = "RunCommandOnTheServer"
    actions   = ["ssm:SendCommand"]
    resources = ["arn:${local.partition}:ec2:${local.region}:${local.account_id}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/Name"
      values   = ["wedding-server"]
    }
  }

  # Reading a command's status and output, and finding the server by its tag, take no
  # resource in IAM.
  statement {
    sid = "ReadCommandResults"
    actions = [
      "ssm:GetCommandInvocation",
      "ec2:DescribeInstances",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "deploy" {
  name   = "wedding-deploy"
  role   = aws_iam_role.deploy.id
  policy = data.aws_iam_policy_document.deploy.json
}

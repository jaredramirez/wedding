# How the owner learns wedding-server or Caddy is restarting: an email from this topic each time
# one exits on its own, at most three an hour each (server/wedding-failed@.service). SNS's first
# 1,000 emails a month are free, and the topic costs nothing. The subscription waits until the
# owner follows the link in AWS's confirmation email (README.md, "The first apply").

resource "aws_sns_topic" "alerts" {
  name = "wedding-alerts"
}

resource "aws_sns_topic_subscription" "owner" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

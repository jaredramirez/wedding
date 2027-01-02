# Session Manager's preferences for the account and region: a session idle for 20 minutes ends
# by itself, so the tunnel a killed `wedding` leaves open closes without anyone. The document's
# name is the one Session Manager reads; if the console made it already, import it first
# (README.md, "The first apply").

resource "aws_ssm_document" "session_preferences" {
  name            = "SSM-SessionManagerRunShell"
  document_type   = "Session"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "1.0"
    description   = "Session Manager preferences for the wedding site"
    sessionType   = "Standard_Stream"
    inputs = {
      idleSessionTimeout          = "20"
      maxSessionDuration          = ""
      runAsEnabled                = false
      runAsDefaultUser            = ""
      s3BucketName                = ""
      s3EncryptionEnabled         = true
      cloudWatchLogGroupName      = ""
      cloudWatchEncryptionEnabled = true
      cloudWatchStreamingEnabled  = false
      kmsKeyId                    = ""
      shellProfile = {
        linux   = ""
        windows = ""
      }
    }
  })
}

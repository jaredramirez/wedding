# `tflint` in infra/, in the infra dev shell, which provides the AWS ruleset.
config {
  call_module_type = "none"
}

plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

plugin "aws" {
  enabled = true
}

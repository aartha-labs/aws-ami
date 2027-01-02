variable "github_repo" {
  type        = string
  default     = "aartha-labs/aws-ami"
  description = "owner/name of the repository whose workflows may assume the roles."
}

variable "github_oidc_sub_prefix" {
  type        = string
  default     = "repo:aartha-labs@147210666/aws-ami@1517202369"
  description = <<-EOT
    Prefix of the OIDC `sub` claim GitHub issues for this repository. The repo
    uses immutable subjects (owner@id/repo@id), so tokens carry
    "<prefix>:ref:refs/heads/main" or "<prefix>:environment:<name>", not
    "repo:owner/name:...". Read it with:
      gh api repos/<owner>/<repo>/actions/oidc/customization/sub --jq .sub_claim_prefix
  EOT

  validation {
    condition     = startswith(var.github_oidc_sub_prefix, "repo:")
    error_message = "The prefix must start with repo:."
  }
}

variable "build_region" {
  type        = string
  default     = "us-east-1"
  description = "Region Packer builds and smoke tests run in. The build role is confined to it."
}

variable "max_session_hours" {
  type        = number
  default     = 4
  description = "Upper bound for role sessions; a build plus smoke test can exceed the 1h default."
}

locals {
  account_id = data.aws_caller_identity.current.account_id

  # regions.txt is the single source of truth shared with scripts/promote.sh.
  regions = [
    for line in split("\n", file("${path.module}/../../regions.txt")) : trimspace(line)
    if trimspace(line) != "" && !startswith(trimspace(line), "#")
  ]

  oidc_host = "token.actions.githubusercontent.com"
}

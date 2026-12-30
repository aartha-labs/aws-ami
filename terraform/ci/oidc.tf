# GitHub Actions OIDC identity provider. AWS no longer validates thumbprints
# for this provider, so none are pinned.
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://${local.oidc_host}"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "trust" {
  for_each = {
    # Plain jobs on main (and ci/* test branches): builds, smoke tests, sweeps.
    build = [
      "${var.github_oidc_sub_prefix}:ref:refs/heads/main",
      "${var.github_oidc_sub_prefix}:ref:refs/heads/ci/*",
    ]
    # Only jobs in the public-ami environment, which requires a reviewer, so
    # nothing becomes public without a human approving the run.
    publish = ["${var.github_oidc_sub_prefix}:environment:public-ami"]
    # Unreviewed scheduled pruning; it can delete managed AMIs but never share.
    prune = ["${var.github_oidc_sub_prefix}:environment:ami-maintenance"]
  }

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringLike"
      variable = "${local.oidc_host}:sub"
      values   = each.value
    }
  }
}

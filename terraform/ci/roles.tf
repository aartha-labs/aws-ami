locals {
  region_arn = "arn:aws:ec2:${var.build_region}:${local.account_id}"
  ci_tags    = ["sprintr:builder", "sprintr:smoke"]
}

# =============================================================================
# Build role: Packer builds and smoke tests, confined to the build region.
# Produces PRIVATE AMIs only; it cannot share, copy or deregister images.
# =============================================================================

resource "aws_iam_role" "build" {
  name                 = "sprintr-ami-build"
  description          = "GitHub Actions (${var.github_repo}): build and smoke-test private runner AMIs"
  assume_role_policy   = data.aws_iam_policy_document.trust["build"].json
  max_session_duration = var.max_session_hours * 3600
}

data "aws_iam_policy_document" "build" {
  statement {
    sid       = "StayInBuildRegion"
    effect    = "Deny"
    actions   = ["ec2:*"]
    resources = ["*"]
    condition {
      test     = "StringNotEquals"
      variable = "aws:RequestedRegion"
      values   = [var.build_region]
    }
  }

  statement {
    sid       = "Read"
    actions   = ["ec2:Describe*", "ec2:GetConsoleOutput"]
    resources = ["*"]
  }

  # Every instance launched by CI must carry a sprintr:builder (Packer
  # run_tags) or sprintr:smoke (scripts/smoke.sh) tag.
  statement {
    sid       = "LaunchTaggedInstances"
    actions   = ["ec2:RunInstances"]
    resources = ["${local.region_arn}:instance/*"]
    condition {
      test     = "ForAnyValue:StringEquals"
      variable = "aws:TagKeys"
      values   = local.ci_tags
    }
  }

  statement {
    sid     = "LaunchSupportingResources"
    actions = ["ec2:RunInstances"]
    resources = [
      "arn:aws:ec2:${var.build_region}::image/*",
      "${local.region_arn}:volume/*",
      "${local.region_arn}:network-interface/*",
      "${local.region_arn}:security-group/*",
      "${local.region_arn}:subnet/*",
      "${local.region_arn}:key-pair/*",
    ]
  }

  dynamic "statement" {
    for_each = local.ci_tags
    content {
      sid = "ManageCiInstances${index(local.ci_tags, statement.value)}"
      actions = [
        "ec2:StopInstances",
        "ec2:TerminateInstances",
        "ec2:ModifyInstanceAttribute",
        "ec2:CreateImage",
      ]
      resources = ["${local.region_arn}:instance/*"]
      condition {
        test     = "StringLike"
        variable = "aws:ResourceTag/${statement.value}"
        values   = ["*"]
      }
    }
  }

  statement {
    sid = "BakeImages"
    actions = [
      "ec2:CreateImage",
      "ec2:RegisterImage",
      "ec2:CreateSnapshot",
      "ec2:CreateVolume",
      "ec2:AttachVolume",
      "ec2:DetachVolume",
      "ec2:DeleteVolume",
    ]
    resources = [
      "arn:aws:ec2:${var.build_region}::image/*",
      "arn:aws:ec2:${var.build_region}::snapshot/*",
      "${local.region_arn}:volume/*",
    ]
  }

  statement {
    sid       = "TagCiResources"
    actions   = ["ec2:CreateTags"]
    resources = ["*"]
  }

  # Packer's temporary key pairs are always named packer_<uuid>.
  statement {
    sid       = "TemporaryKeyPairs"
    actions   = ["ec2:CreateKeyPair", "ec2:ImportKeyPair", "ec2:DeleteKeyPair"]
    resources = ["${local.region_arn}:key-pair/packer_*"]
  }

  statement {
    sid       = "CreateTemporarySecurityGroups"
    actions   = ["ec2:CreateSecurityGroup"]
    resources = ["${local.region_arn}:security-group/*", "${local.region_arn}:vpc/*"]
  }

  # Packer tags its temporary security group with run_tags; only those can be
  # opened up or deleted.
  statement {
    sid = "ManageTemporarySecurityGroups"
    actions = [
      "ec2:AuthorizeSecurityGroupIngress",
      "ec2:RevokeSecurityGroupIngress",
      "ec2:DeleteSecurityGroup",
    ]
    resources = ["${local.region_arn}:security-group/*"]
    condition {
      test     = "StringLike"
      variable = "aws:ResourceTag/sprintr:builder"
      values   = ["*"]
    }
  }
}

resource "aws_iam_role_policy" "build" {
  name   = "build-private-amis"
  role   = aws_iam_role.build.id
  policy = data.aws_iam_policy_document.build.json
}

# =============================================================================
# Publish role: copy, share publicly, deprecate and prune Sprintr AMIs.
# Assumable only from the public-ami (reviewed) and ami-maintenance
# GitHub Environments. Mutations require sprintr:managed=true.
# =============================================================================

resource "aws_iam_role" "publish" {
  name                 = "sprintr-ami-publish"
  description          = "GitHub Actions (${var.github_repo}): publish and prune runner AMIs"
  assume_role_policy   = data.aws_iam_policy_document.trust["publish"].json
  max_session_duration = var.max_session_hours * 3600
}

data "aws_iam_policy_document" "publish" {
  statement {
    sid       = "Read"
    actions   = ["ec2:Describe*", "ec2:GetImageBlockPublicAccessState"]
    resources = ["*"]
  }

  # promote.sh copies with --copy-image-tags, so copies arrive managed.
  statement {
    sid       = "CopyImages"
    actions   = ["ec2:CopyImage"]
    resources = ["*"]
  }

  statement {
    sid = "PublishManagedImages"
    actions = [
      "ec2:ModifyImageAttribute",
      "ec2:EnableImageDeprecation",
      "ec2:DeregisterImage",
      "ec2:CreateTags",
    ]
    resources = ["arn:aws:ec2:*::image/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/sprintr:managed"
      values   = ["true"]
    }
  }

  # Snapshots of fresh regional copies are untagged until promote.sh tags them.
  statement {
    sid       = "TagSnapshots"
    actions   = ["ec2:CreateTags"]
    resources = ["arn:aws:ec2:*::snapshot/*"]
  }

  statement {
    sid       = "PruneManagedSnapshots"
    actions   = ["ec2:DeleteSnapshot"]
    resources = ["arn:aws:ec2:*::snapshot/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/sprintr:managed"
      values   = ["true"]
    }
  }
}

resource "aws_iam_role_policy" "publish" {
  name   = "publish-managed-amis"
  role   = aws_iam_role.publish.id
  policy = data.aws_iam_policy_document.publish.json
}

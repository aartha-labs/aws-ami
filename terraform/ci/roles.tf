locals {
  region_arn = "arn:aws:ec2:${var.build_region}:${local.account_id}"
  ci_tags    = ["gitsnap:builder", "gitsnap:smoke"]
}

# =============================================================================
# Build role: Packer builds and smoke tests, confined to the build region.
# Produces PRIVATE AMIs only; it cannot share, copy or deregister images.
# =============================================================================

resource "aws_iam_role" "build" {
  name                 = "gitsnap-ami-build"
  description          = "GitHub Actions (${var.github_repo}): build and smoke-test private runner AMIs"
  assume_role_policy   = data.aws_iam_policy_document.trust["build"].json
  max_session_duration = var.max_session_hours * 3600
}

data "aws_iam_policy_document" "build" {
  # Everything stays in the build region except DescribeImages, which
  # scripts/next-ami-version.sh needs in every published region so AMI names
  # never clash with promoted copies.
  statement {
    sid         = "StayInBuildRegion"
    effect      = "Deny"
    not_actions = ["ec2:DescribeImages"]
    resources   = ["*"]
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

  # Every instance launched by CI must carry a gitsnap:builder (Packer
  # run_tags) or gitsnap:smoke (scripts/smoke.sh) tag.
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

  # Tags may be set while creating a resource, and later only on the baked
  # image and its snapshots. Retagging existing instances or security groups
  # would let the role grant itself the gitsnap:builder tag the statements
  # above rely on.
  # Packer deregisters a half-built AMI and deletes its snapshots when a build
  # fails after CreateImage. Allowed only for images CI created (launch tag
  # gitsnap:builder) that never got gitsnap:managed, i.e. never finished, so
  # finished and published AMIs stay out of reach. Also used by
  # scripts/sweep-orphans.sh.
  dynamic "statement" {
    for_each = {
      DeregisterUnfinishedImages = ["ec2:DeregisterImage", "arn:aws:ec2:${var.build_region}::image/*"]
      DeleteUnfinishedSnapshots  = ["ec2:DeleteSnapshot", "arn:aws:ec2:${var.build_region}::snapshot/*"]
    }
    content {
      sid       = statement.key
      actions   = [statement.value[0]]
      resources = [statement.value[1]]
      condition {
        test     = "StringLike"
        variable = "aws:ResourceTag/gitsnap:builder"
        values   = ["*"]
      }
      condition {
        test     = "Null"
        variable = "aws:ResourceTag/gitsnap:managed"
        values   = ["true"]
      }
    }
  }

  statement {
    sid       = "TagOnCreate"
    actions   = ["ec2:CreateTags"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:CreateAction"
      values = [
        "RunInstances",
        "CreateSecurityGroup",
        "CreateKeyPair",
        "ImportKeyPair",
        "CreateImage",
        "RegisterImage",
        "CreateSnapshot",
        "CreateVolume",
      ]
    }
  }

  # gitsnap:builder may only be set at creation (TagOnCreate): adding it later
  # would let this role tag any image or snapshot into DeregisterUnfinished*.
  statement {
    sid     = "TagBakedImages"
    actions = ["ec2:CreateTags"]
    resources = [
      "arn:aws:ec2:${var.build_region}::image/*",
      "arn:aws:ec2:${var.build_region}::snapshot/*",
    ]
    condition {
      test     = "ForAllValues:StringNotEquals"
      variable = "aws:TagKeys"
      values   = ["gitsnap:builder"]
    }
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
      variable = "aws:ResourceTag/gitsnap:builder"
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
# Publish role: copy, share publicly and deprecate GitSnap AMIs. Assumable
# only from the reviewed public-ami GitHub Environment. Mutations require
# gitsnap:managed=true.
# =============================================================================

resource "aws_iam_role" "publish" {
  name                 = "gitsnap-ami-publish"
  description          = "GitHub Actions (${var.github_repo}): publish runner AMIs (reviewed)"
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

  # --copy-image-tags tags the new copy as it is created, before it carries
  # gitsnap:managed, so PublishManagedImages cannot cover it. Allow CreateTags
  # on images only as part of CopyImage.
  statement {
    sid       = "TagImageCopies"
    actions   = ["ec2:CreateTags"]
    resources = ["arn:aws:ec2:*::image/*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:CreateAction"
      values   = ["CopyImage"]
    }
  }

  statement {
    sid = "PublishManagedImages"
    actions = [
      "ec2:ModifyImageAttribute",
      "ec2:EnableImageDeprecation",
      "ec2:CreateTags",
    ]
    resources = ["arn:aws:ec2:*::image/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/gitsnap:managed"
      values   = ["true"]
    }
  }

  # Snapshots of fresh regional copies are untagged until promote.sh tags them.
  statement {
    sid       = "TagSnapshots"
    actions   = ["ec2:CreateTags"]
    resources = ["arn:aws:ec2:*::snapshot/*"]
  }
}

resource "aws_iam_role_policy" "publish" {
  name   = "publish-managed-amis"
  role   = aws_iam_role.publish.id
  policy = data.aws_iam_policy_document.publish.json
}

# =============================================================================
# Prune role: deregister old GitSnap AMIs and delete their snapshots.
# Assumable only from the ami-maintenance GitHub Environment (main only, no
# reviewer). It cannot copy, tag or share images.
# =============================================================================

resource "aws_iam_role" "prune" {
  name                 = "gitsnap-ami-prune"
  description          = "GitHub Actions (${var.github_repo}): prune old runner AMIs"
  assume_role_policy   = data.aws_iam_policy_document.trust["prune"].json
  max_session_duration = var.max_session_hours * 3600
}

data "aws_iam_policy_document" "prune" {
  statement {
    sid       = "Read"
    actions   = ["ec2:Describe*"]
    resources = ["*"]
  }

  statement {
    sid       = "DeregisterManagedImages"
    actions   = ["ec2:DeregisterImage"]
    resources = ["arn:aws:ec2:*::image/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/gitsnap:managed"
      values   = ["true"]
    }
  }

  statement {
    sid       = "DeleteManagedSnapshots"
    actions   = ["ec2:DeleteSnapshot"]
    resources = ["arn:aws:ec2:*::snapshot/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/gitsnap:managed"
      values   = ["true"]
    }
  }

  # LEGACY sprintr: remove once no sprintr-runner-* AMIs remain. Images baked
  # before the rename carry sprintr:managed; scripts/prune.sh replaces them
  # with GitSnap images. Separate statements because conditions in one
  # statement are ANDed.
  dynamic "statement" {
    for_each = {
      DeregisterLegacyImages = ["ec2:DeregisterImage", "arn:aws:ec2:*::image/*"]
      DeleteLegacySnapshots  = ["ec2:DeleteSnapshot", "arn:aws:ec2:*::snapshot/*"]
    }
    content {
      sid       = statement.key
      actions   = [statement.value[0]]
      resources = [statement.value[1]]
      condition {
        test     = "StringEquals"
        variable = "aws:ResourceTag/sprintr:managed"
        values   = ["true"]
      }
    }
  }
}

resource "aws_iam_role_policy" "prune" {
  name   = "prune-managed-amis"
  role   = aws_iam_role.prune.id
  policy = data.aws_iam_policy_document.prune.json
}

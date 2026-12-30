locals {
  built_at = timestamp()
  # <date>-<n>, computed by scripts/next-ami-version.sh so the name is unique
  # across every region in regions.txt.
  ami_name  = "sprintr-runner-${var.os_id}-${var.os_version}-${var.arch}-${var.ami_version}"
  repo_root = "${path.root}/.."

  # Discovery contract consumed by launch tooling, promote.sh and prune.sh.
  # Bump sprintr:manifest-schema when /etc/sprintr/ami-manifest.json changes shape.
  image_tags = {
    "Name"                    = local.ami_name
    "sprintr:managed"         = "true"
    "sprintr:os"              = var.os_id
    "sprintr:os-version"      = var.os_version
    "sprintr:arch"            = var.arch
    "sprintr:runner-version"  = var.runner_version
    "sprintr:ami-version"     = var.ami_version
    "sprintr:manifest-schema" = "1"
    "sprintr:source-ami"      = "{{ .SourceAMI }}"
    "sprintr:source-ami-name" = "{{ .SourceAMIName }}"
    "sprintr:build-sha"       = var.git_sha
  }
}

source "amazon-ebs" "runner" {
  region        = var.build_region
  instance_type = var.instance_type[var.arch]
  subnet_id     = var.subnet_id == "" ? null : var.subnet_id

  source_ami_filter {
    owners      = [var.source_owner]
    most_recent = true
    filters = {
      name                = var.source_name_pattern[var.arch]
      architecture        = var.arch
      virtualization-type = "hvm"
      root-device-type    = "ebs"
      state               = "available"
    }
  }

  # Secrets hygiene: the build instance never gets an instance profile or
  # EC2 user data, so no credentials can end up on the public snapshot.
  ssh_username = var.ssh_username
  ssh_timeout  = "10m"

  # Packer's temporary SG only admits SSH from the machine running Packer.
  temporary_security_group_source_public_ip = true

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  launch_block_device_mappings {
    device_name           = var.root_device_name
    volume_size           = var.root_volume_size
    volume_type           = "gp3"
    delete_on_termination = true
  }

  ami_name      = local.ami_name
  ena_support   = true
  sriov_support = true
  # ami_description and imds_support are set by scripts/promote.sh: Packer
  # applies both through ec2:ModifyImageAttribute, which the build role
  # deliberately lacks so it can never make an image public.

  # Public AMIs cannot have encrypted snapshots. The image stays private in the
  # build region until scripts/promote.sh copies it and opens it up.
  encrypt_boot = false
  ami_groups   = []

  tags          = local.image_tags
  snapshot_tags = local.image_tags
  run_tags = {
    "Name"            = "packer-${local.ami_name}"
    "sprintr:builder" = "packer"
  }
}

build {
  sources = ["source.amazon-ebs.runner"]

  provisioner "shell" {
    execute_command = "chmod +x {{ .Path }}; sudo env {{ .Vars }} bash {{ .Path }}"
    environment_vars = [
      "OS_ID=${var.os_id}",
      "OS_VERSION=${var.os_version}",
      "ARCH=${var.arch}",
      "RUNNER_VERSION=${var.runner_version}",
      "RUNNER_SHA256=${var.runner_sha256}",
      "SOURCE_AMI=${build.SourceAMI}",
      "BUILD_SHA=${var.git_sha}",
      "BUILT_AT=${local.built_at}",
      "BUILD_USER=${var.ssh_username}",
    ]
    scripts = [
      "${local.repo_root}/provision/00-wait-cloud-init.sh",
      "${local.repo_root}/provision/05-upgrade-packages.sh",
      "${local.repo_root}/provision/10-base-packages.sh",
      "${local.repo_root}/provision/20-install-runner.sh",
      "${local.repo_root}/provision/30-os-tuning.sh",
      "${local.repo_root}/provision/40-manifest.sh",
      "${local.repo_root}/provision/80-validate.sh",
    ]
  }

  # Must stay the last provisioner: it removes authorized_keys, so nothing
  # that needs a fresh SSH connection may run after it.
  provisioner "shell" {
    execute_command  = "chmod +x {{ .Path }}; sudo env {{ .Vars }} bash {{ .Path }}"
    environment_vars = ["BUILD_USER=${var.ssh_username}"]
    script           = "${local.repo_root}/provision/90-cleanup.sh"
  }

  post-processor "manifest" {
    output     = "packer-manifest.json"
    strip_path = true
    custom_data = {
      os_id          = var.os_id
      os_version     = var.os_version
      arch           = var.arch
      runner_version = var.runner_version
      ami_name       = local.ami_name
    }
  }
}

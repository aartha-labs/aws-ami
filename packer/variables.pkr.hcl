# ---------------------------------------------------------------------------
# Per-distro inputs (set by distros/<distro>.pkrvars.hcl)
# ---------------------------------------------------------------------------

variable "os_id" {
  type        = string
  description = "Short OS identifier used in AMI names and tags, e.g. ubuntu, al2023, centos-stream."
}

variable "os_version" {
  type        = string
  description = "OS version used in AMI names and tags, e.g. 24.04, 2023, 9."
}

variable "source_owner" {
  type        = string
  description = "AWS account ID (or alias such as 'amazon') that publishes the base AMI."
}

variable "source_name_pattern" {
  type        = map(string)
  description = "Base AMI name filter keyed by arch (x86_64, arm64). Vendors spell arch differently."
}

variable "ssh_username" {
  type        = string
  description = "Default cloud-init user on the base AMI."
}

variable "root_device_name" {
  type        = string
  description = "Root device of the base AMI (/dev/sda1 or /dev/xvda)."
}

# ---------------------------------------------------------------------------
# Build inputs (set by the Makefile / CI)
# ---------------------------------------------------------------------------

variable "arch" {
  type        = string
  description = "EC2 architecture: x86_64 or arm64."

  validation {
    condition     = contains(["x86_64", "arm64"], var.arch)
    error_message = "The arch must be x86_64 or arm64."
  }
}

variable "runner_version" {
  type        = string
  description = "actions/runner version without the leading v, e.g. 2.338.0."
}

variable "runner_sha256" {
  type        = string
  description = "sha256 of actions-runner-linux-<arch>-<version>.tar.gz for this arch."

  validation {
    condition     = can(regex("^[0-9a-f]{64}$", var.runner_sha256))
    error_message = "The runner_sha256 must be a 64 character lowercase hex digest."
  }
}

variable "ami_version" {
  type        = string
  description = "<YYYYMMDD>-<n> suffix of the AMI name; scripts/next-ami-version.sh picks the next free n."

  validation {
    condition     = can(regex("^[0-9]{8}-[0-9]+$", var.ami_version))
    error_message = "The ami_version must look like 20261230-1."
  }
}

variable "build_region" {
  type    = string
  default = "us-east-1"
}

variable "instance_type" {
  type = map(string)
  default = {
    x86_64 = "c6i.large"
    arm64  = "c7g.large"
  }
}

variable "root_volume_size" {
  type        = number
  default     = 10
  description = "Root volume size in GiB. Launches can grow it but never shrink below this."
}

variable "subnet_id" {
  type        = string
  default     = ""
  description = "Optional build subnet. Empty uses the default VPC."
}

variable "git_sha" {
  type        = string
  default     = "local"
  description = "Commit of this repo the image was built from."
}

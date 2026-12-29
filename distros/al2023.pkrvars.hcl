os_id        = "al2023"
os_version   = "2023"
source_owner = "amazon"
source_name_pattern = {
  x86_64 = "al2023-ami-2023.*-kernel-*-x86_64"
  arm64  = "al2023-ami-2023.*-kernel-*-arm64"
}
ssh_username     = "ec2-user"
root_device_name = "/dev/xvda"

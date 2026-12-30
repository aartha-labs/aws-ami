# Public AMI sharing is blocked by default on newer accounts; unblock it in
# every region the images are published to. scripts/promote.sh refuses to run
# while a region is still blocked.
resource "aws_ec2_image_block_public_access" "this" {
  for_each = toset(local.regions)

  region = each.value
  state  = "unblocked"
}

# Tier "mvp": the CAS and RBE scheduler on the system nodes and two build
# workers, one per worker node, with the CAS on an EBS gp3 volume. Every image
# this tier runs is public; the license token is still needed to pull the chart.

module "nativelink" {
  source  = "TraceMachina/nativelink/aws"
  version = "~> 0.1"

  tier              = "mvp"
  aws_profile       = var.aws_profile
  api_allowed_cidrs = var.api_allowed_cidrs

  nativelink_license_token = var.nativelink_license_token

  # Use x86_64 instance types: the published worker images are amd64 only.
  system_pool = {
    instance_type = "m6i.xlarge" # 4 vCPU, 16 GiB
    size          = 1
    disk_gbs      = 100
  }

  worker_pool = {
    instance_type = "m6id.2xlarge" # 8 vCPU, 32 GiB, 474 GB local NVMe
    size          = 2
    autoscaling   = false
    min_count     = 0
    max_count     = 2
    disk_gbs      = 100
    local_nvme    = true
    spot          = false
  }

  # Replace with an image carrying your toolchain. It must match the
  # container-image property your build client sends, byte for byte.
  worker_image = "docker.io/buildpack-deps:bookworm"

  # Internal NLB: reachable from the VPC and anything routed into it.
  cas_load_balancer = "internal"
}

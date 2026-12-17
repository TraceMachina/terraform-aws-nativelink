# Tier "full": everything in "mvp", plus the Web UI, self-service API, BEP ETL,
# Redis, Postgres and MongoDB, the worker provisioner, and S3 as the CAS
# backend, reached through IRSA with no access keys.

module "nativelink" {
  source  = "TraceMachina/nativelink/aws"
  version = "~> 0.1"

  tier              = "full"
  name_prefix       = "nativelink"
  aws_profile       = var.aws_profile
  api_allowed_cidrs = var.api_allowed_cidrs

  nativelink_license_token = var.nativelink_license_token

  # One NAT gateway per zone keeps outbound access in the other zones if one
  # zone fails; one for the VPC is cheaper.
  single_nat_gateway = false

  # Extra cluster admins beyond whoever runs the first apply.
  # admin_principal_arns = ["arn:aws:iam::123456789012:role/platform-admins"]

  # Room for Redis, Postgres, MongoDB, the UI, API, ETL, worker provisioner,
  # Prometheus and ingress-nginx.
  system_pool = {
    instance_type = "m6i.2xlarge" # 8 vCPU, 32 GiB
    size          = 3
    disk_gbs      = 150
  }

  # The worker provisioner creates worker pods from queued actions, and the
  # cluster autoscaler adds nodes for them, from zero.
  worker_pool = {
    instance_type = "m6id.2xlarge" # 8 vCPU, 32 GiB, 474 GB local NVMe
    size          = 2
    autoscaling   = true
    min_count     = 0
    max_count     = 4
    disk_gbs      = 100
    local_nvme    = true
    spot          = false
  }

  worker_image = "docker.io/buildpack-deps:bookworm"

  # Empty derives "<name_prefix>-cas-<account id>-<region>".
  # s3_bucket_name = "myorg-nativelink-cas"
  # s3_kms_key_arn = "arn:aws:kms:us-east-2:123456789012:key/..."
  s3_object_expiry_days = 30

  cas_load_balancer = "internal"
  # The UI has no login of its own unless OAuth2 is configured: keep it
  # internal, or put an identity proxy in front.
  ui_load_balancer = "internal"

  # Ingress needs a domain: an NLB has a DNS name, not a fixed IP.
  # ingress_domain     = "nl.example.com"
  # route53_zone_id    = "Z0123456789ABCDEFGHIJ" # creates *.nl.example.com
  # ingress_acme_email = "platform@example.com"  # Let's Encrypt via cert-manager
  # ingress_load_balancer = "public"            # needed for ACME
}

# ─────────────────────────────────────────────────────────────────────────────
# VPC
#
# Private subnets hold every node and pod (the VPC CNI gives each pod a real
# VPC address from its node's subnet); public subnets hold only the NAT
# gateways and any internet-facing load balancer. S3 traffic skips the NAT
# through a gateway endpoint, since CAS reads and writes are the deployment's
# largest traffic and NAT bills per GB.
# ─────────────────────────────────────────────────────────────────────────────

data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  azs = length(var.availability_zones) > 0 ? var.availability_zones : slice(data.aws_availability_zones.available.names, 0, 3)

  # /18 private subnets (16k addresses each, sized for pod IPs) and /24 public
  # ones, carved from vpc_cidr.
  private_subnets = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 2, i)]
  public_subnets  = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 8, 240 + i)]
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.7"

  name = var.name_prefix
  cidr = var.vpc_cidr
  azs  = local.azs

  private_subnets = local.private_subnets
  public_subnets  = local.public_subnets

  enable_nat_gateway     = true
  single_nat_gateway     = var.single_nat_gateway
  one_nat_gateway_per_az = !var.single_nat_gateway
  enable_dns_hostnames   = true

  # Where Kubernetes places load balancers: internet-facing in public,
  # internal in private.
  public_subnet_tags  = { "kubernetes.io/role/elb" = 1 }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = 1 }
}

# The private subnets as EKS sees them, by way of the NAT gateway IDs. Nothing
# in the cluster otherwise refers to the NAT, so Terraform would start node
# groups before it exists (nodes that cannot reach ECR or the EKS API never
# join) and delete it while the cluster is still being torn down.
locals {
  cluster_subnet_ids = length(module.vpc.natgw_ids) > 0 ? module.vpc.private_subnets : module.vpc.private_subnets
}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${local.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.vpc.private_route_table_ids

  tags = { Name = "${var.name_prefix}-s3" }
}

provider "aws" {
  region  = var.region
  profile = var.aws_profile != "" ? var.aws_profile : null

  default_tags {
    tags = var.tags
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# Kubernetes / Helm auth
#
# A short-lived token from `aws eks get-token` for this cluster by name. No
# kubeconfig context is read, so a stray `kubectl config use-context` cannot
# point an apply at another cluster. The AWS CLI must be installed on whatever
# host runs `terraform apply`, with the same credentials Terraform uses.
# ─────────────────────────────────────────────────────────────────────────────

locals {
  kube_exec = {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args = concat(
      ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.region, "--output", "json"],
      var.aws_profile != "" ? ["--profile", var.aws_profile] : [],
    )
  }
}

provider "kubernetes" {
  host                   = module.eks.cluster_endpoint
  cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)

  exec {
    api_version = local.kube_exec.api_version
    command     = local.kube_exec.command
    args        = local.kube_exec.args
  }
}

provider "helm" {
  kubernetes {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)

    exec {
      api_version = local.kube_exec.api_version
      command     = local.kube_exec.command
      args        = local.kube_exec.args
    }
  }
}

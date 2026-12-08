provider "aws" {
  region  = var.region
  profile = var.aws_profile != "" ? var.aws_profile : null

  default_tags {
    tags = { managed_by = "terraform", stack = "nativelink" }
  }
}

# A short-lived token from `aws eks get-token` for this cluster, so no
# kubeconfig context is read. Needs the AWS CLI on the host running Terraform.
locals {
  kube_exec = {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args = concat(
      ["eks", "get-token", "--cluster-name", module.nativelink.cluster_name, "--region", var.region, "--output", "json"],
      var.aws_profile != "" ? ["--profile", var.aws_profile] : [],
    )
  }
}

provider "kubernetes" {
  host                   = module.nativelink.cluster_endpoint
  cluster_ca_certificate = base64decode(module.nativelink.cluster_certificate_authority_data)

  exec {
    api_version = local.kube_exec.api_version
    command     = local.kube_exec.command
    args        = local.kube_exec.args
  }
}

provider "helm" {
  kubernetes {
    host                   = module.nativelink.cluster_endpoint
    cluster_ca_certificate = base64decode(module.nativelink.cluster_certificate_authority_data)

    exec {
      api_version = local.kube_exec.api_version
      command     = local.kube_exec.command
      args        = local.kube_exec.args
    }
  }
}

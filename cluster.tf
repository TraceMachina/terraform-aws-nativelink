# ─────────────────────────────────────────────────────────────────────────────
# EKS cluster and node groups
# ─────────────────────────────────────────────────────────────────────────────

data "aws_ec2_instance_type" "worker" {
  instance_type = var.worker_pool.instance_type
}

locals {
  # Worker pod sizing in nativelink.tf reads these, so the instance type is
  # the one source of truth for vCPUs, memory and scratch disk.
  worker_vcpus      = data.aws_ec2_instance_type.worker.default_vcpus
  worker_memory_gbs = floor(data.aws_ec2_instance_type.worker.memory_size / 1024)
  worker_local_nvme = var.worker_pool.local_nvme && data.aws_ec2_instance_type.worker.instance_storage_supported
  worker_disk_gbs   = local.worker_local_nvme ? data.aws_ec2_instance_type.worker.total_instance_storage : var.worker_pool.disk_gbs

  # AL2023 nodeadm: stripe the instance store and put the kubelet, containerd
  # and pod logs on it, so build trees (emptyDir) live on local NVMe.
  nvme_nodeadm = [{
    content_type = "application/node.eks.aws"
    content      = <<-EOT
      ---
      apiVersion: node.eks.aws/v1alpha1
      kind: NodeConfig
      spec:
        instance:
          localStorage:
            strategy: RAID0
    EOT
  }]

  node_defaults = {
    ami_type        = "AL2023_x86_64_STANDARD"
    use_name_prefix = false
    # IMDSv2 only, hop limit 1: pods can't reach the node's metadata service, so
    # a build can't take the node role. Everything that calls AWS uses IRSA.
    metadata_options = { http_endpoint = "enabled", http_tokens = "required", http_put_response_hop_limit = 1 }
  }

  root_disk = { for pool, gbs in { system = var.system_pool.disk_gbs, workers = var.worker_pool.disk_gbs } : pool => {
    xvda = {
      device_name = "/dev/xvda"
      ebs         = { volume_size = gbs, volume_type = "gp3", encrypted = true, delete_on_termination = true }
    }
  } }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.29"

  name               = "${var.name_prefix}-eks"
  kubernetes_version = var.kubernetes_version

  vpc_id     = module.vpc.vpc_id
  subnet_ids = local.cluster_subnet_ids

  endpoint_public_access       = var.api_endpoint_is_public
  endpoint_public_access_cidrs = var.api_allowed_cidrs
  endpoint_private_access      = true

  # Whoever runs the first apply is cluster admin, so the kubernetes and helm
  # providers can install everything below. More admins: admin_principal_arns.
  enable_cluster_creator_admin_permissions = true
  access_entries = { for i, arn in var.admin_principal_arns : "admin-${i}" => {
    principal_arn = arn
    policy_associations = {
      admin = {
        policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
        access_scope = { type = "cluster" }
      }
    }
  } }

  addons = {
    vpc-cni    = { before_compute = true }
    kube-proxy = {}
    coredns    = {}
    # EKS ships no working block storage driver: without this addon every PVC
    # (CAS, Redis, Postgres, MongoDB, Prometheus) stays Pending.
    aws-ebs-csi-driver = {
      # The ARN through the policy attachment, so the role has its policy
      # before the controller starts and runs its EC2 health check.
      service_account_role_arn = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${aws_iam_role_policy_attachment.ebs_csi.role}"
    }
  }

  # Refers to the cleanup step below, so on destroy the cluster goes first.
  cluster_tags = { "nativelink.com/volume-cleanup" = terraform_data.delete_volumes_on_destroy.id }

  eks_managed_node_groups = {
    # Runs the CAS + RBE scheduler, and in tier "full" the UI, self-service
    # API, BEP ETL, Redis, Postgres and MongoDB.
    system = merge(local.node_defaults, {
      instance_types        = [var.system_pool.instance_type]
      min_size              = var.system_pool.size
      max_size              = var.system_pool.size
      desired_size          = var.system_pool.size
      block_device_mappings = local.root_disk.system
      labels                = { "nativelink.com/pool" = "system" }
    })

    # Build workers. Untainted, selected by the nativelink.com/pool label.
    workers = merge(local.node_defaults, {
      instance_types        = [var.worker_pool.instance_type]
      capacity_type         = var.worker_pool.spot ? "SPOT" : "ON_DEMAND"
      min_size              = var.worker_pool.autoscaling ? var.worker_pool.min_count : var.worker_pool.size
      max_size              = var.worker_pool.autoscaling ? var.worker_pool.max_count : var.worker_pool.size
      desired_size          = var.worker_pool.autoscaling ? max(var.worker_pool.min_count, 1) : var.worker_pool.size
      block_device_mappings = local.root_disk.workers
      labels                = { "nativelink.com/pool" = "worker" }
      cloudinit_pre_nodeadm = local.worker_local_nvme ? local.nvme_nodeadm : []
    })
  }
}

data "aws_caller_identity" "current" {}

# The region of the aws provider the caller passes in.
data "aws_region" "current" {}

locals {
  region = data.aws_region.current.region
}

# ── EBS CSI driver ───────────────────────────────────────────────────────────

resource "aws_iam_role" "ebs_csi" {
  name = "${var.name_prefix}-ebs-csi"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = module.eks.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = { StringEquals = {
        "${module.eks.oidc_provider}:sub" = "system:serviceaccount:kube-system:ebs-csi-controller-sa"
        "${module.eks.oidc_provider}:aud" = "sts.amazonaws.com"
      } }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

# gp3, encrypted, as the default class. EKS's own gp2 class is not marked
# default and has no encryption.
resource "kubernetes_storage_class" "gp3" {
  metadata {
    name        = "gp3"
    annotations = { "storageclass.kubernetes.io/is-default-class" = "true" }
  }

  storage_provisioner    = "ebs.csi.aws.com"
  reclaim_policy         = "Delete"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters             = { type = "gp3", encrypted = "true" }

  depends_on = [module.eks]
}

# ── Volumes on destroy ───────────────────────────────────────────────────────

# `helm uninstall` leaves StatefulSet volumes (Redis, Postgres, MongoDB,
# Prometheus) behind by design, and the CAS volume's deletion is asynchronous,
# so tearing the cluster down strands them as billed, unattached EBS volumes.
# The cluster's tags refer to this resource, so on destroy this runs
# after the cluster and its nodes are gone, when every volume has detached,
# and deletes the ones the EBS CSI driver tagged with this cluster's name.
resource "terraform_data" "delete_volumes_on_destroy" {
  input = {
    cluster = "${var.name_prefix}-eks"
    region  = local.region
    profile = var.aws_profile
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["/bin/bash", "-c"]
    environment = {
      CLUSTER = self.input.cluster
      REGION  = self.input.region
      PROFILE = self.input.profile
    }
    command = <<-EOT
      set -u
      aws_() { if [ -n "$PROFILE" ]; then aws --profile "$PROFILE" --region "$REGION" "$@"; else aws --region "$REGION" "$@"; fi; }
      filter="Name=tag:ebs.csi.aws.com/cluster-name,Values=$CLUSTER"
      # Detaching finishes shortly after the instances terminate.
      for _ in $(seq 36); do
        busy=$(aws_ ec2 describe-volumes --filters "$filter" Name=status,Values=in-use,detaching,creating --query 'length(Volumes)' --output text)
        [ "$busy" = "0" ] && break
        sleep 5
      done
      for v in $(aws_ ec2 describe-volumes --filters "$filter" Name=status,Values=available --query 'Volumes[].VolumeId' --output text); do
        echo "deleting $v"
        aws_ ec2 delete-volume --volume-id "$v" || true
      done
    EOT
  }
}

# ── Scale from zero ──────────────────────────────────────────────────────────

# The cluster autoscaler builds a node template for an empty group from its
# ASG's tags. Managed node group labels do not reach the ASG, and the
# autoscaler cannot read the root volume from the launch template, so without
# these a worker pod never triggers a scale-up from zero.
resource "aws_autoscaling_group_tag" "worker_template" {
  for_each = var.worker_pool.autoscaling ? {
    "k8s.io/cluster-autoscaler/node-template/label/nativelink.com/pool"   = "worker"
    "k8s.io/cluster-autoscaler/node-template/resources/ephemeral-storage" = "${floor(local.worker_disk_gbs * 0.85)}Gi"
  } : {}

  autoscaling_group_name = module.eks.eks_managed_node_groups["workers"].node_group_autoscaling_group_names[0]

  tag {
    key                 = each.key
    value               = each.value
    propagate_at_launch = false
  }
}

# EKS takes a few seconds to honour a new access policy association. Without
# this, the first Kubernetes call can be refused as the cluster creator.
resource "time_sleep" "cluster_access" {
  create_duration = "30s"
  triggers        = { endpoint = module.eks.cluster_endpoint }

  depends_on = [module.eks]
}

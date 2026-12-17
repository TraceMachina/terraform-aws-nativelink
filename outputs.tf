output "cluster_name" {
  description = "Name of the EKS cluster."
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "EKS API endpoint, for configuring the kubernetes and helm providers."
  # Through the wait in cluster.tf, so providers configured from it start after
  # the cluster creator's access is in effect.
  value = time_sleep.cluster_access.triggers["endpoint"]

  precondition {
    condition = length(var.api_allowed_cidrs) > 0 || !(
      var.api_endpoint_is_public
      || var.cas_load_balancer == "public"
      || var.ui_load_balancer == "public"
      || (var.features.ingress && var.ingress_load_balancer == "public")
    )
    error_message = "Set api_allowed_cidrs to the ranges that may reach the public EKS API endpoint and any public load balancer (CAS, UI, ingress), e.g. your office or VPN egress. [\"0.0.0.0/0\"] opens them to the internet; make the endpoint private and the load balancers internal to need none."
  }

  precondition {
    condition     = var.ingress_acme_email == "" || (var.features.ingress && var.ingress_domain != "" && var.ingress_load_balancer == "public")
    error_message = "ingress_acme_email needs features.ingress, an ingress_domain, and ingress_load_balancer = \"public\": Let's Encrypt has to reach the ingress on port 80."
  }
}

output "cluster_certificate_authority_data" {
  description = "Base64 cluster CA certificate, for configuring the kubernetes and helm providers."
  value       = module.eks.cluster_certificate_authority_data
}

output "kubeconfig_command" {
  description = "Merge credentials for this EKS cluster into ~/.kube/config."
  value       = "aws eks update-kubeconfig --region ${local.region} --name ${module.eks.cluster_name}${var.aws_profile != "" ? " --profile ${var.aws_profile}" : ""}"
}

output "vpc_id" {
  description = "ID of the VPC (for peering, Transit Gateway attachments or VPC endpoints)."
  value       = module.vpc.vpc_id
}

output "vpc_cidr" {
  description = "VPC CIDR. With the VPC CNI, pods take addresses from the private subnets in this range, so it is the source of NativeLink traffic: security groups on machines NativeLink must reach should admit it."
  value       = var.vpc_cidr
}

output "private_subnet_ids" {
  description = "Private subnets holding the nodes and pods."
  value       = module.vpc.private_subnets
}

output "node_security_group_id" {
  description = "Security group shared by every node (and so every pod). Reference it in the inbound rules of machines NativeLink must reach."
  value       = module.eks.node_security_group_id
}

output "cas_endpoint_command" {
  description = "Resolve the CAS address once the Network Load Balancer has provisioned."
  value       = var.cas_load_balancer == "none" ? "kubectl -n ${var.kubernetes_namespace} port-forward svc/${local.cas_service_name} 50051:50051" : "kubectl -n ${var.kubernetes_namespace} get svc ${local.cas_lb_service_name} -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'"
}

output "bazel_flags" {
  description = "Flags pointing Bazel at this deployment. Substitute the CAS load balancer hostname for CAS_HOST (and UI_HOST in tier \"full\"). In tier \"full\" with worker_mode = \"provisioner\" every action must name a container-image: the worker provisioner launches that image, and an action without one is never run."
  value = local.is_full ? join(" ", [
    "--remote_cache=grpc://CAS_HOST:50051",
    "--remote_executor=grpc://CAS_HOST:50051",
    "--remote_instance_name=main",
    "--bes_backend=grpc://CAS_HOST:50081",
    "--bes_results_url=http://UI_HOST/a/onprem/build",
    # The provisioner launches the image each action names; with none it
    # creates no worker and the action queues forever.
    "--remote_default_exec_properties=container-image=${var.worker_image}",
    ]) : join(" ", [
    "--remote_cache=grpc://CAS_HOST:50051",
    "--remote_executor=grpc://CAS_HOST:50051",
    "--remote_instance_name=main",
  ])
}

output "s3" {
  description = "S3 bucket backing the CAS and the IAM role the nativelink ServiceAccount assumes (tier \"full\")."
  value = local.is_full ? {
    bucket   = aws_s3_bucket.cas[0].id
    role_arn = aws_iam_role.cas[0].arn
  } : null
}

output "ingress_lb_hostname" {
  description = "DNS name of the ingress controller's NLB. Point *.<ingress_domain> at it (a CNAME), unless route53_zone_id already does."
  value       = local.ingress_lb_hostname != "" ? local.ingress_lb_hostname : null
}

output "ui_endpoint_command" {
  description = "Resolve the Web UI address (tier \"full\")."
  value       = local.is_full ? (var.ui_load_balancer == "none" ? "kubectl -n ${var.kubernetes_namespace} port-forward svc/${local.chart_fullname}-ui-onprem 8080:80" : "kubectl -n ${var.kubernetes_namespace} get svc ${local.chart_fullname}-ui-onprem -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'") : null
}

output "feature_summary" {
  description = "Which optional features this deployment actually enabled, after mutual exclusions were resolved."
  value = {
    tier               = var.tier
    worker_mode        = local.is_full ? var.worker_mode : "static"
    worker_autoscaling = var.worker_pool.autoscaling
    worker_local_nvme  = local.worker_local_nvme
    provisioner_mode   = local.is_full && var.worker_mode == "provisioner" ? var.provisioner_mode : "n/a"
    monitoring         = local.is_full ? var.features.monitoring : false
    dedup              = local.is_full ? var.features.dedup : false
    hints              = local.is_full ? var.features.hints : false
    bbbrowser          = local.is_full ? var.features.bbbrowser : false
    cas_hpa            = local.is_full ? var.features.cas_hpa : false
    cas_filesystem_pvc = local.is_full ? local.cas_pvc_enabled : true
    worker_hpa         = local.is_full ? local.worker_hpa_enabled : false
    persistent_workers = local.is_full ? local.persistent_workers_enabled : false
    ingress            = local.is_full ? local.ingress_enabled : false
    oauth2             = local.is_full ? nonsensitive(local.oauth2_enabled) : false
    max_action_timeout = var.max_action_timeout
  }
}

output "kubernetes_namespace" {
  description = "Namespace the NativeLink release is installed into."
  value       = var.kubernetes_namespace
}

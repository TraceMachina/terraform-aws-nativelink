# ─────────────────────────────────────────────────────────────────────────────
# Cluster addons
#
# Prerequisites the NativeLink chart's optional features depend on:
#
#   cas.serviceMonitor / workers.podMonitor / redis.metrics.serviceMonitor
#       need monitoring.coreos.com CRDs. Without them Helm fails the release
#       with "no matches for kind ServiceMonitor".
#   ingress / webOnPrem.ui.ingress
#       need an IngressClass with a controller behind it.
#
#   cas.hpa / workers.specs[*].hpa
#       need metrics.k8s.io, which EKS does not serve without metrics-server.
#   worker_pool.autoscaling
#       needs the cluster autoscaler; EKS managed node groups do not scale on
#       pending pods by themselves.
#
# The EBS CSI driver and the gp3 StorageClass are in cluster.tf.
# ─────────────────────────────────────────────────────────────────────────────

locals {
  addons = var.cluster_addons

  # Restrict ingress-nginx LoadBalancer source ranges when api_allowed_cidrs is
  # narrowed and ACME HTTP-01 is not open to the internet.
  # A public ingress takes clients from api_allowed_cidrs only; an internal one
  # is reachable from the VPC. ACME's port 80 is opened on its own below.
  ingress_restrict_sources = var.ingress_load_balancer == "public" && length(var.api_allowed_cidrs) > 0

  # A fixed NodePort for HTTP, so the ACME rule can open only that port.
  ingress_http_node_port = 30080

  # A Network Load Balancer is L4 TCP pass-through, so gRPC and HTTP/2 survive
  # end to end. externalTrafficPolicy: Local preserves client source IPs for
  # access logs and loadBalancerSourceRanges.
  ingress_nginx_values = yamlencode({
    controller = {
      service = merge(
        {
          externalTrafficPolicy = "Local"
          annotations = merge(
            { "service.beta.kubernetes.io/aws-load-balancer-type" = "nlb" },
            var.ingress_load_balancer == "internal" ? {
              "service.beta.kubernetes.io/aws-load-balancer-internal" = "true"
            } : {},
          )
        },
        local.acme_requested ? { nodePorts = { http = local.ingress_http_node_port } } : {},
        local.ingress_restrict_sources ? {
          loadBalancerSourceRanges = var.api_allowed_cidrs
        } : {},
      )

      # A cache artifact is not a web form. The default 1m body cap rejects any
      # blob above it, and the default 60s read timeout kills long-running
      # Execute streams mid-build.
      config = {
        "proxy-body-size"           = "0"
        "proxy-read-timeout"        = "3600"
        "proxy-send-timeout"        = "3600"
        "grpc-read-timeout"         = "3600"
        "grpc-send-timeout"         = "3600"
        "use-http2"                 = "true"
        "allow-snippet-annotations" = "true"
        # Bazel sends its request metadata in a header with dots in its name,
        # which nginx drops by default; NativeLink then cannot tell which build
        # or target an action belongs to. It also passes names with underscores,
        # for every Ingress here: give other applications a controller of their own.
        "ignore-invalid-headers" = "false"
      }

      admissionWebhooks = { enabled = true }
      nodeSelector      = { "nativelink.com/pool" = "system" }
      resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { cpu = "1", memory = "1Gi" }
      }
    }
  })

  # Scrapes the chart's ServiceMonitors and PodMonitors. Deliberately modest:
  # enough to power the bundled Grafana dashboard and alerts without crowding
  # the system pool.
  kube_prometheus_values = yamlencode({
    # The chart's monitors carry no `release` label, so the operator must be
    # told to select every monitor in the cluster rather than only its own.
    prometheus = {
      prometheusSpec = {
        serviceMonitorSelectorNilUsesHelmValues = false
        podMonitorSelectorNilUsesHelmValues     = false
        ruleSelectorNilUsesHelmValues           = false
        retention                               = "7d"
        nodeSelector                            = { "nativelink.com/pool" = "system" }
        resources = {
          requests = { cpu = "200m", memory = "1Gi" }
          limits   = { cpu = "1", memory = "2Gi" }
        }
        storageSpec = {
          volumeClaimTemplate = {
            spec = {
              storageClassName = kubernetes_storage_class.gp3.metadata[0].name
              accessModes      = ["ReadWriteOnce"]
              resources        = { requests = { storage = "${var.prometheus_pvc_size_gbs}Gi" } }
            }
          }
        }
      }
    }

    grafana = {
      enabled       = var.cluster_addons.grafana
      adminPassword = try(random_password.grafana[0].result, "")
      nodeSelector  = { "nativelink.com/pool" = "system" }
      resources = {
        requests = { cpu = "50m", memory = "128Mi" }
        limits   = { cpu = "500m", memory = "512Mi" }
      }
    }

    nodeExporter = { enabled = false }
    alertmanager = { enabled = false }
    prometheusOperator = {
      nodeSelector = { "nativelink.com/pool" = "system" }
      resources = {
        requests = { cpu = "50m", memory = "128Mi" }
        limits   = { cpu = "500m", memory = "512Mi" }
      }
    }
  })
}

resource "random_password" "grafana" {
  count   = local.addons.monitoring && local.addons.grafana ? 1 : 0
  length  = 20
  special = false
}

# ── metrics-server ───────────────────────────────────────────────────────────

resource "helm_release" "metrics_server" {
  count = local.addons.metrics_server ? 1 : 0

  name       = "metrics-server"
  namespace  = "kube-system"
  repository = "https://kubernetes-sigs.github.io/metrics-server/"
  chart      = "metrics-server"
  version    = var.addon_versions.metrics_server

  values = [yamlencode({ nodeSelector = { "nativelink.com/pool" = "system" } })]

  depends_on = [module.eks]
}

# ── cluster-autoscaler (worker_pool.autoscaling) ─────────────────────────────

resource "aws_iam_role" "autoscaler" {
  count = var.worker_pool.autoscaling ? 1 : 0

  name = "${var.name_prefix}-cluster-autoscaler"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = module.eks.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = { StringEquals = {
        "${module.eks.oidc_provider}:sub" = "system:serviceaccount:kube-system:cluster-autoscaler"
        "${module.eks.oidc_provider}:aud" = "sts.amazonaws.com"
      } }
    }]
  })
}

# Reads everywhere; writes only on this cluster's groups.
resource "aws_iam_role_policy" "autoscaler" {
  count = var.worker_pool.autoscaling ? 1 : 0

  name = "autoscale"
  role = aws_iam_role.autoscaler[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "autoscaling:DescribeAutoScalingGroups", "autoscaling:DescribeAutoScalingInstances",
          "autoscaling:DescribeLaunchConfigurations", "autoscaling:DescribeScalingActivities",
          "autoscaling:DescribeTags", "ec2:DescribeImages", "ec2:DescribeInstanceTypes",
          "ec2:DescribeLaunchTemplateVersions", "ec2:GetInstanceTypesFromInstanceRequirements",
          "eks:DescribeNodegroup",
        ]
        Resource = "*"
      },
      {
        Effect    = "Allow"
        Action    = ["autoscaling:SetDesiredCapacity", "autoscaling:TerminateInstanceInAutoScalingGroup"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:ResourceTag/k8s.io/cluster-autoscaler/${module.eks.cluster_name}" = "owned" } }
      },
    ]
  })
}

resource "helm_release" "cluster_autoscaler" {
  count = var.worker_pool.autoscaling ? 1 : 0

  name       = "cluster-autoscaler"
  namespace  = "kube-system"
  repository = "https://kubernetes.github.io/autoscaler"
  chart      = "cluster-autoscaler"
  version    = var.addon_versions.cluster_autoscaler

  values = [yamlencode({
    fullnameOverride = "cluster-autoscaler"
    cloudProvider    = "aws"
    awsRegion        = local.region
    autoDiscovery    = { clusterName = module.eks.cluster_name }
    rbac = { serviceAccount = {
      name        = "cluster-autoscaler"
      annotations = { "eks.amazonaws.com/role-arn" = aws_iam_role.autoscaler[0].arn }
    } }
    nodeSelector = { "nativelink.com/pool" = "system" }
    extraArgs = {
      expander                        = "random"
      "scale-down-unneeded-time"      = "10m"
      "scale-down-delay-after-add"    = "10m"
      "max-node-provision-time"       = "15m"
      "skip-nodes-with-system-pods"   = true
      "skip-nodes-with-local-storage" = false
    }
  })]

  # Its pod needs the node groups, or helm waits out its timeout for a node.
  depends_on = [aws_iam_role_policy.autoscaler, module.eks]
}

# ── kube-prometheus-stack ────────────────────────────────────────────────────

resource "kubernetes_namespace" "monitoring" {
  count = local.addons.monitoring ? 1 : 0

  metadata {
    name = "monitoring"
  }

  depends_on = [module.eks]
}

resource "helm_release" "kube_prometheus_stack" {
  count = local.addons.monitoring ? 1 : 0

  name       = "kube-prometheus-stack"
  namespace  = kubernetes_namespace.monitoring[0].metadata[0].name
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  version    = var.addon_versions.kube_prometheus_stack

  values = [local.kube_prometheus_values]

  # The CRDs are large enough that the default 300s apply routinely times out
  # on a cold cluster.
  timeout = 1200
  wait    = true

  depends_on = [
    module.eks,
  ]
}

# ── ingress-nginx ────────────────────────────────────────────────────────────

# HTTP-01: Let's Encrypt validates from addresses it doesn't publish, so port 80
# opens to everyone, on the HTTP NodePort only. 443 stays on api_allowed_cidrs.
resource "aws_vpc_security_group_ingress_rule" "ingress_acme" {
  count = local.acme_requested ? 1 : 0

  security_group_id = module.eks.node_security_group_id
  description       = "ACME HTTP-01 to the ingress controller"
  ip_protocol       = "tcp"
  from_port         = local.ingress_http_node_port
  to_port           = local.ingress_http_node_port
  cidr_ipv4         = "0.0.0.0/0"
}

resource "helm_release" "ingress_nginx" {
  count = local.addons.ingress_nginx ? 1 : 0

  name             = "ingress-nginx"
  namespace        = "ingress-nginx"
  repository       = "https://kubernetes.github.io/ingress-nginx"
  chart            = "ingress-nginx"
  version          = var.addon_versions.ingress_nginx
  create_namespace = true

  values = [local.ingress_nginx_values]

  timeout = 900
  wait    = true

  depends_on = [
    module.eks,
  ]
}

# ─────────────────────────────────────────────────────────────────────────────
# Certificates for the ingress hosts
#
# Only when ingress_acme_email is set. Without it the module either takes a
# certificate the caller supplies (ingress_tls_cert_pem) or serves plaintext,
# and neither installs cert-manager.
# ─────────────────────────────────────────────────────────────────────────────

resource "helm_release" "cert_manager" {
  count = local.acme_requested ? 1 : 0

  name             = "cert-manager"
  namespace        = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = var.addon_versions.cert_manager
  create_namespace = true

  set {
    name  = "crds.enabled"
    value = "true"
  }

  set {
    name  = "nodeSelector.nativelink\\.com/pool"
    value = "system"
  }

  timeout = 600
  wait    = true

  depends_on = [
    module.eks,
    helm_release.ingress_nginx,
  ]
}

resource "helm_release" "acme_issuer" {
  count = local.acme_requested ? 1 : 0

  name      = local.acme_issuer_name
  namespace = "cert-manager"
  chart     = "${path.module}/charts/acme-issuer"

  set {
    name  = "email"
    value = var.ingress_acme_email
  }

  set {
    name  = "server"
    value = var.ingress_acme_staging ? "https://acme-staging-v02.api.letsencrypt.org/directory" : "https://acme-v02.api.letsencrypt.org/directory"
  }

  timeout = 300
  wait    = true

  depends_on = [helm_release.cert_manager]
}

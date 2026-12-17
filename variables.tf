# ─────────────────────────────────────────────────────────────────────────────
# Account / region
# ─────────────────────────────────────────────────────────────────────────────

variable "aws_profile" {
  description = "AWS CLI profile for the module's own `aws` calls (the volume cleanup on destroy) and the kubeconfig_command output. Set it to the profile your aws provider uses; empty uses the default credential chain."
  type        = string
  default     = ""
}

# ─────────────────────────────────────────────────────────────────────────────
# Tier selection
# ─────────────────────────────────────────────────────────────────────────────

variable "tier" {
  description = <<-EOT
    Which deployment to build.

      "mvp"  — CAS + RBE scheduler on a filesystem store, one worker pool of two
               nodes. No S3, no UI, no Redis/Postgres/Mongo. Runs
               entirely on public images; a license token is still needed to
               pull the chart itself unless chart_source is a local path.

      "full" — Everything in "mvp" plus the on-prem Web UI, self-service API,
               BEP ETL, Redis/Postgres/MongoDB, and S3 as the durable CAS
               backend. Requires nativelink_license_token.
  EOT
  type        = string
  default     = "mvp"

  validation {
    condition     = contains(["mvp", "full"], var.tier)
    error_message = "tier must be \"mvp\" or \"full\"."
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# Naming
# ─────────────────────────────────────────────────────────────────────────────

variable "name_prefix" {
  description = "Prefix applied to every created AWS resource name (VPC, cluster, IAM roles, bucket)."
  type        = string
  default     = "nativelink"
}

variable "kubernetes_namespace" {
  description = "Namespace the NativeLink release is installed into."
  type        = string
  default     = "nativelink"
}

variable "helm_release_name" {
  description = "Helm release name. Becomes the prefix of every in-cluster object (e.g. <release>-cas)."
  type        = string
  default     = "nativelink"
}

# ─────────────────────────────────────────────────────────────────────────────
# Networking
# ─────────────────────────────────────────────────────────────────────────────

variable "vpc_cidr" {
  description = "Address space for the VPC. Must not overlap any peered VPC, Transit Gateway attachment or on-prem network you intend to reach. A /16 is split into one /18 private subnet per zone (nodes and pods) and one /24 public subnet per zone (NAT and internet-facing load balancers)."
  type        = string
  default     = "10.20.0.0/16"
}

variable "availability_zones" {
  description = "Availability zones to spread subnets and nodes across, e.g. [\"us-east-2a\", \"us-east-2b\", \"us-east-2c\"]. Empty takes the region's first three."
  type        = list(string)
  default     = []
}

variable "single_nat_gateway" {
  description = "One NAT gateway for the whole VPC (cheaper) instead of one per zone (the other zones keep outbound access if one zone fails). S3 traffic bypasses the NAT through a gateway endpoint either way."
  type        = bool
  default     = true
}

variable "api_endpoint_is_public" {
  description = <<-EOT
    Expose the EKS API endpoint publicly. Keep true for a laptop-driven
    `terraform apply` (and restrict api_allowed_cidrs); set false for a
    private cluster reachable only from inside the VPC / VPN. The private
    endpoint is always on, so nodes never leave the VPC to reach it.
  EOT
  type        = bool
  default     = true
}

variable "api_allowed_cidrs" {
  description = "CIDRs allowed to reach the public EKS API endpoint and any public load balancer (CAS, UI, ingress), e.g. your office or VPN egress range. Required while any of those is public; [\"0.0.0.0/0\"] opens them to the internet and has to be asked for. Internal load balancers take clients from the VPC."
  type        = list(string)
  default     = []
}

# ─────────────────────────────────────────────────────────────────────────────
# Cluster + node pools
# ─────────────────────────────────────────────────────────────────────────────

variable "kubernetes_version" {
  description = "EKS Kubernetes version. Set explicitly: the node groups' AMI lookup must know it at plan time. Upgrade one minor version at a time. The chart requires >= 1.27."
  type        = string
  default     = "1.36"

  validation {
    condition     = can(regex("^1\\.[0-9]+$", var.kubernetes_version))
    error_message = "kubernetes_version must be a minor version such as \"1.36\"."
  }
}

variable "admin_principal_arns" {
  description = "IAM role or user ARNs granted cluster-admin through EKS access entries, beyond whoever runs the first apply (who is always admin)."
  type        = list(string)
  default     = []
}

variable "system_pool" {
  description = <<-EOT
    Managed node group running the CAS/scheduler and (tier "full") the UI,
    API, ETL, Redis, Postgres and MongoDB.

    The instance type MUST be x86_64 (e.g. m6i.xlarge, m7i.2xlarge).
    NativeLink's published worker images are amd64-only and the chart pins
    kubernetes.io/arch: amd64, so Graviton nodes will not schedule these pods.
  EOT
  type = object({
    instance_type = string
    size          = number
    disk_gbs      = number
  })
  default = {
    instance_type = "m6i.xlarge" # 4 vCPU, 16 GiB RAM
    size          = 3
    disk_gbs      = 100
  }
}

variable "worker_pool" {
  description = <<-EOT
    Managed node group running NativeLink build workers. vCPUs and memory are
    read from the instance type, and worker pod requests, limits and
    scheduler capacity are derived from them.

      local_nvme  — on instance types with local NVMe (the "d" families, e.g.
                    m6id, c6id), stripe it and put the kubelet's disk there,
                    so build trees live on fast free scratch instead of EBS.
                    Ignored on types without instance storage.
      spot        — Spot capacity. Cheaper; an interrupted action is retried.
      autoscaling — the cluster autoscaler scales between min_count and
                    max_count on pending worker pods (pairs with the worker
                    provisioner in tier "full").
  EOT
  type = object({
    instance_type = string
    size          = number
    autoscaling   = bool
    min_count     = number
    max_count     = number
    disk_gbs      = number
    local_nvme    = bool
    spot          = bool
  })
  default = {
    instance_type = "m6id.2xlarge" # 8 vCPU, 32 GiB RAM, 474 GB NVMe
    size          = 2
    autoscaling   = false
    min_count     = 0
    max_count     = 4
    disk_gbs      = 100
    local_nvme    = true
    spot          = false
  }

  validation {
    condition     = !var.worker_pool.autoscaling || var.worker_pool.max_count >= var.worker_pool.min_count
    error_message = "worker_pool.max_count must be at least min_count."
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# S3 (tier "full")
# ─────────────────────────────────────────────────────────────────────────────

variable "s3_bucket_name" {
  description = "Globally unique S3 bucket name for the CAS. Empty derives \"<name_prefix>-cas-<account id>-<region>\"."
  type        = string
  default     = ""
}

variable "s3_kms_key_arn" {
  description = "KMS key ARN for bucket encryption (SSE-KMS). Empty uses S3-managed keys (SSE-S3). The CAS role is granted use of this key."
  type        = string
  default     = ""
}

variable "s3_object_expiry_days" {
  description = "Delete CAS objects this many days after they were written, so the cache does not grow without bound. 0 keeps everything."
  type        = number
  default     = 30
}

variable "s3_force_destroy" {
  description = "Let `terraform destroy` delete the bucket while it still holds objects. A build cache holds only reproducible blobs."
  type        = bool
  default     = true
}

variable "object_store_shards" {
  description = "Number of key prefixes the CAS spreads objects across in the bucket, to stay under S3's per-prefix request rate limits."
  type        = number
  default     = 10
}

# ─────────────────────────────────────────────────────────────────────────────
# NativeLink chart
# ─────────────────────────────────────────────────────────────────────────────

variable "chart_version" {
  description = "Version of the NativeLink enterprise Helm chart. This module is written against 1.10.2 (NativeLink v1.10.2). Ignored when chart_source is a local path, where Chart.yaml decides."
  type        = string
  default     = "1.10.2"
}

variable "chart_source" {
  description = <<-EOT
    Where to install the chart from. Either:

      - an OCI registry ref, the default, e.g. "oci://helm.nativelink.dev/nativelink".
        The chart artifact is license-gated, so this needs
        nativelink_license_token even for tier "mvp", whose IMAGES are public.
        Terraform authenticates the pull directly; no separate
        `helm registry login` is required.

      - a local path to an unpacked chart directory or a packaged .tgz.
  EOT
  type        = string
  default     = "oci://helm.nativelink.dev/nativelink"
}

variable "extra_values" {
  description = <<-EOT
    Extra Helm values, as a YAML document, merged OVER the values this module
    renders (Helm's later-file-wins merge). Use it to set any chart key the
    module has no variable for, without editing values/*.tftpl.
  EOT
  type        = string
  default     = ""
}

variable "nativelink_license_token" {
  description = <<-EOT
    NativeLink enterprise license token. One credential, two jobs:

      - pulling the CHART from the license-gated registry (required at BOTH
        tiers whenever chart_source is an oci:// ref);
      - pulling the license-gated UI, self-service API, BEP ETL and
        worker-provisioner IMAGES in tier "full".

    Prefer passing this through TF_VAR_nativelink_license_token rather than
    writing it into a tfvars file.
  EOT
  type        = string
  default     = ""
  sensitive   = true
}

variable "nativelink_image_tag" {
  description = "Overrides the NativeLink CAS/worker image tag. Empty uses the chart appVersion (v1.10.2 for chart 1.10.2)."
  type        = string
  default     = ""
}

variable "worker_image" {
  description = "Toolchain image build actions execute inside. Must be linux/amd64, carry CA certificates, and match the container-image platform property clients send byte for byte."
  type        = string
  default     = "docker.io/buildpack-deps:bookworm"
}

variable "worker_replicas_per_node" {
  description = "Static mode: NativeLink worker pods per worker node. The worker Deployment gets worker_pool.size (min_count when autoscaling, at least 1) times this many replicas."
  type        = number
  default     = 1
}

variable "storage_class_name" {
  description = "Kubernetes StorageClass for CAS, Redis, Postgres and MongoDB PVCs. Prometheus always uses \"gp3\". This module creates \"gp3\" (encrypted, EBS CSI) and makes it the default."
  type        = string
  default     = "gp3"
}

variable "cas_pvc_size_gbs" {
  description = "Size of the CAS PersistentVolumeClaim in GiB (used in tier \"mvp\", or tier \"full\" when features.cas_hpa is false)."
  type        = number
  default     = 200
}

variable "cas_local_cache_gbs" {
  description = "Budget for the CAS filesystem upper tier when features.cas_hpa disables the PVC and the tier falls back to an emptyDir on the node OS disk."
  type        = number
  default     = 20
}

# ─────────────────────────────────────────────────────────────────────────────
# Exposure & data stores
# ─────────────────────────────────────────────────────────────────────────────

variable "cas_load_balancer" {
  description = <<-EOT
    How build clients reach the CAS on :50051 (and BEP on :50081).

      "internal" — internal Network Load Balancer with private VPC addresses.
      "public"   — internet-facing Network Load Balancer.
      "none"     — ClusterIP only; reach it via ingress or kubectl port-forward.
  EOT
  type        = string
  default     = "internal"

  validation {
    condition     = contains(["internal", "public", "none"], var.cas_load_balancer)
    error_message = "cas_load_balancer must be internal, public or none."
  }
}

variable "ui_load_balancer" {
  description = <<-EOT
    How the on-prem Web UI is exposed when tier = "full". Same options as
    cas_load_balancer.

    The UI carries no authentication of its own unless oauth2 is configured —
    keep this "internal" (or "none" behind ingress + OAuth2) unless you are
    putting an identity proxy in front of it.
  EOT
  type        = string
  default     = "internal"

  validation {
    condition     = contains(["internal", "public", "none"], var.ui_load_balancer)
    error_message = "ui_load_balancer must be internal, public or none."
  }
}

variable "redis_replicas" {
  description = "Redis replica count. Sentinel needs at least 2 for a quorum of 2."
  type        = number
  default     = 2
}

variable "redis_memory_gbs" {
  description = "Memory request per Redis replica, in GiB. Redis maxmemory is set one GiB below this and the pod limit two above."
  type        = number
  default     = 6
}

# ─────────────────────────────────────────────────────────────────────────────
# Cluster addons
# ─────────────────────────────────────────────────────────────────────────────

variable "cluster_addons" {
  description = <<-EOT
    Prerequisites the NativeLink chart's optional features depend on (the
    EBS CSI driver is always installed, in cluster.tf; the cluster
    autoscaler follows worker_pool.autoscaling):

      metrics_server -> metrics.k8s.io, which EKS does not serve by default.
                       Required by cas.hpa and workers.specs[*].hpa.
      monitoring    -> monitoring.coreos.com CRDs + Prometheus. Required by
                       cas.serviceMonitor, workers.podMonitor and
                       redis.metrics.serviceMonitor.
      ingress_nginx -> IngressClass and controller for ingress / UI ingress.
      grafana       -> dashboards; pairs with enableGrafanaDashboard.
  EOT
  type = object({
    metrics_server = bool
    monitoring     = bool
    ingress_nginx  = bool
    grafana        = bool
  })
  default = {
    metrics_server = true
    monitoring     = true
    ingress_nginx  = true
    grafana        = true
  }
}

variable "addon_versions" {
  description = "Pinned addon Helm chart versions so re-applies install tested releases."
  type = object({
    kube_prometheus_stack = string
    ingress_nginx         = string
    cert_manager          = string
    metrics_server        = string
    cluster_autoscaler    = string
  })
  default = {
    kube_prometheus_stack = "91.4.0"
    ingress_nginx         = "4.15.1"
    cert_manager          = "1.16.2"
    metrics_server        = "3.13.0"
    cluster_autoscaler    = "9.52.1"
  }
}

variable "prometheus_pvc_size_gbs" {
  description = "Prometheus TSDB volume size in GiB."
  type        = number
  default     = 50
}

# ─────────────────────────────────────────────────────────────────────────────
# NativeLink feature surface
# ─────────────────────────────────────────────────────────────────────────────

variable "features" {
  description = <<-EOT
    Optional NativeLink chart features for tier "full". Each is independently
    switchable so a deployment can be tailored or bisected without editing the
    values templates.

      monitoring         OTel collector, ServiceMonitors, PodMonitor, Redis
                         exporter, Grafana dashboard. Needs cluster_addons.monitoring.
      dedup              Content-defined chunking for large blobs + existence cache.
      hints              Origin events plus historical resource hints.
      hints_sync         Refresh hints from the on-prem API (needs hints).
      bbbrowser          Buildbarn browser for inspecting actions and outputs.
      cas_hpa            Horizontal autoscaling for the CAS. Forces the CAS
                         filesystem PVC off (RWO disks cannot back >1 replica).
      worker_hpa         Horizontal autoscaling for static worker specs (ignored
                         in provisioner mode).
      persistent_workers Declares Bazel remote persistent-worker platform
                         properties on the scheduler.
      ingress            gRPC ingress for CAS/BES and HTTP ingress for the UI.
                         Needs cluster_addons.ingress_nginx.
  EOT
  type = object({
    monitoring         = bool
    dedup              = bool
    hints              = bool
    hints_sync         = bool
    bbbrowser          = bool
    cas_hpa            = bool
    worker_hpa         = bool
    persistent_workers = bool
    ingress            = bool
  })
  default = {
    monitoring         = true
    dedup              = true
    hints              = true
    hints_sync         = false
    bbbrowser          = true
    cas_hpa            = true
    worker_hpa         = false
    persistent_workers = true
    ingress            = true
  }
}

variable "worker_mode" {
  description = <<-EOT
    How worker pods are created in tier "full".

      "provisioner" — the Rust worker-provisioner creates and drains pods from
                      queue demand, scaling from zero.
      "static"      — a fixed-replica worker Deployment. Fewer moving parts.
  EOT
  type        = string
  default     = "provisioner"

  validation {
    condition     = contains(["static", "provisioner"], var.worker_mode)
    error_message = "worker_mode must be \"static\" or \"provisioner\"."
  }
}

variable "provisioner_mode" {
  description = "\"active\" creates and drains worker pods; \"shadow\" logs decisions without acting."
  type        = string
  default     = "active"

  validation {
    condition     = contains(["active", "shadow"], var.provisioner_mode)
    error_message = "provisioner_mode must be \"active\" or \"shadow\"."
  }
}

variable "provisioner_workers" {
  description = "Worker count bounds for the provisioner's build pool."
  type = object({
    min = number
    max = number
  })
  default = {
    min = 0
    max = 4
  }
}

variable "worker_init_tag" {
  description = "Optional override for nativelink-worker-init tag. Empty follows the chart appVersion (v1.10.2 for chart 1.10.2)."
  type        = string
  default     = ""
}

variable "cas_replicas" {
  description = "CAS replica count in tier \"full\". Above 1 requires Redis + S3."
  type        = number
  default     = 2
}

variable "cas_max_replicas" {
  description = "Upper bound for the CAS HPA."
  type        = number
  default     = 4
}

variable "worker_max_replicas" {
  description = "Upper bound for the static worker HPA (only when worker_mode = \"static\" and features.worker_hpa = true)."
  type        = number
  default     = 4
}

variable "max_action_timeout" {
  description = "Ceiling on a single action's runtime, in seconds."
  type        = number
  default     = 3600
}

variable "ingress_tls_secret_name" {
  description = "Name of a kubernetes.io/tls Secret in the NativeLink namespace for the cas., bes. and ui. ingress hosts. Empty serves plaintext unless ingress_acme_email is set."
  type        = string
  default     = ""
}

variable "ingress_load_balancer" {
  description = <<-EOT
    The ingress controller's Network Load Balancer, which serves the cas., bes.
    and ui. hosts: "internal" (reachable from the VPC) or "public" (clients
    from api_allowed_cidrs only). ingress_acme_email needs "public".
  EOT
  type        = string
  default     = "internal"

  validation {
    condition     = contains(["internal", "public"], var.ingress_load_balancer)
    error_message = "ingress_load_balancer must be internal or public."
  }
}

variable "ingress_acme_email" {
  description = "Contact email for Let's Encrypt. Setting it installs cert-manager and a ClusterIssuer, and opens the ingress's HTTP port to the internet for HTTP-01 validation; 443 stays on api_allowed_cidrs. Needs ingress_domain and ingress_load_balancer = \"public\"."
  type        = string
  default     = ""
}

variable "ingress_acme_staging" {
  description = "Issue from Let's Encrypt staging CA instead of production while validating DNS and firewall rules."
  type        = bool
  default     = false
}

variable "ingress_tls_cert_pem" {
  description = "PEM certificate chain for ingress_tls_secret_name (leaf first). Used with ingress_tls_key_pem when not using ACME."
  type        = string
  default     = ""
}

variable "ingress_tls_key_pem" {
  description = "PEM private key matching ingress_tls_cert_pem."
  type        = string
  default     = ""
  sensitive   = true
}

variable "ingress_domain" {
  description = <<-EOT
    Base domain for the cas., bes. and ui. ingress hosts, e.g. "nl.example.com".
    Ingress is off without it: an NLB has a DNS name rather than a fixed IP,
    so there is no sslip.io fallback. Point *.<domain> at the ingress NLB
    (output ingress_lb_hostname), or set route53_zone_id to have Terraform
    create that record.
  EOT
  type        = string
  default     = ""
}

variable "route53_zone_id" {
  description = "Route 53 hosted zone ID that holds ingress_domain. When set, Terraform creates the *.<ingress_domain> CNAME to the ingress NLB."
  type        = string
  default     = ""
}

variable "oauth2" {
  description = <<-EOT
    OIDC single sign-on for the web UI (e.g. Amazon Cognito, Okta, Microsoft Entra ID).
    Disabled unless issuer_url, client_id and client_secret are all set.
    For Microsoft Entra ID, set user_claim = "oid".
    cookie_secret must be 32 characters; left empty, Terraform generates one.
  EOT
  type = object({
    issuer_url        = string
    client_id         = string
    client_secret     = string
    provider          = string
    user_claim        = string
    redirect_url_base = string
    cookie_secret     = string
  })
  default = {
    issuer_url        = ""
    client_id         = ""
    client_secret     = ""
    provider          = "OIDC"
    user_claim        = ""
    redirect_url_base = ""
    cookie_secret     = ""
  }
  sensitive = true
}

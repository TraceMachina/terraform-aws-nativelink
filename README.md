# NativeLink Enterprise on Amazon EKS

A Terraform module that runs [NativeLink](https://nativelink.com) Enterprise,
a remote build cache and remote execution service, on Amazon EKS. It creates:

- a VPC with private subnets, NAT and an S3 gateway endpoint
- an EKS cluster with a system node group and a build-worker node group
- the EBS CSI driver with an encrypted `gp3` default StorageClass,
  metrics-server and, when worker autoscaling is on, the cluster autoscaler
- ingress-nginx and kube-prometheus-stack with Grafana, in both tiers
  (`cluster_addons` turns them off)
- an S3 bucket for the cache, reached through IRSA (tier `full`)
- the NativeLink Enterprise Helm chart

## Before you start

- Terraform 1.7 or later.
- The AWS CLI, signed in to the account to deploy into. Terraform's
  `kubernetes` and `helm` providers authenticate with `aws eks get-token`, and
  the module deletes leftover EBS volumes with it on destroy. If you use a
  named profile, `export AWS_PROFILE=<name>` before running Terraform. Setting
  the module's `aws_profile` as well adds `--profile` to the printed
  `kubeconfig_command`.
- Room for the defaults in the account and region: 28 on-demand standard vCPUs
  (three m6i.xlarge system nodes and two m6id.2xlarge workers) and one more VPC.
  New accounts and unused regions often allow only 16 vCPUs and 5 VPCs, and
  hitting either fails partway through the apply. Check the vCPU limit with:

  ```sh
  aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A --region <region> --query Quota.Value
  ```

- `kubectl`, to check the deployment and reach it.
- A NativeLink Enterprise license token. Both tiers need it to pull the chart,
  and tier `full` also pulls license-gated images with it.

## Usage

Simple usage is as follows. The
[examples](https://github.com/TraceMachina/terraform-aws-nativelink/tree/main/examples)
folder has more.

```hcl
# The kubernetes and helm providers must point at the cluster the module
# creates, like the following. Both get a token from the AWS CLI.
locals {
  region = "us-east-2"
}

provider "aws" {
  region = local.region
}

provider "kubernetes" {
  host                   = module.nativelink.cluster_endpoint
  cluster_ca_certificate = base64decode(module.nativelink.cluster_certificate_authority_data)

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", module.nativelink.cluster_name, "--region", local.region, "--output", "json"]
  }
}

provider "helm" {
  kubernetes {
    host                   = module.nativelink.cluster_endpoint
    cluster_ca_certificate = base64decode(module.nativelink.cluster_certificate_authority_data)

    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", module.nativelink.cluster_name, "--region", local.region, "--output", "json"]
    }
  }
}

module "nativelink" {
  source  = "TraceMachina/nativelink/aws"
  version = "~> 0.1"

  tier                     = "mvp"
  api_allowed_cidrs        = var.api_allowed_cidrs
  nativelink_license_token = var.nativelink_license_token
}

variable "api_allowed_cidrs" {
  description = "Public CIDRs that may reach the cluster API: your IP as a /32, or your office or VPN egress range."
  type        = list(string)
}

variable "nativelink_license_token" {
  sensitive = true
}
```

To read the module's outputs from the shell, as the steps below do, export the
ones you need from your configuration too:

```hcl
output "kubeconfig_command" { value = module.nativelink.kubeconfig_command }
output "cas_endpoint_command" { value = module.nativelink.cas_endpoint_command }
output "bazel_flags" { value = module.nativelink.bazel_flags }
output "ui_endpoint_command" { value = module.nativelink.ui_endpoint_command }
output "s3" { value = module.nativelink.s3 }
```

Then deploy. The first apply takes about 20 minutes:

```sh
export TF_VAR_nativelink_license_token="..."
# Your public IPv4 address, which https://ipinfo.io/ip also shows in a browser.
# Use your office or VPN egress range instead if you have one.
export TF_VAR_api_allowed_cidrs="[\"$(curl -4 -s https://ipinfo.io/ip)/32\"]"
terraform init
terraform apply
```

If your network leaves through more than one public address, list each of
them, or use the egress range. When the cluster API refuses the address in
use, Helm waits up to 15 minutes and then fails with `Kubernetes cluster
unreachable`; add the address and run `terraform apply` again.

Check that everything came up:

```sh
$(terraform output -raw kubeconfig_command)
bash .terraform/modules/nativelink/scripts/verify-deployment.sh
```

The first command merges the cluster into your kubeconfig and makes it the
current context. In tier `full`, pass the script the bucket as well, so it
checks that the cache is being written:

```sh
S3_BUCKET=$(terraform output -json s3 | jq -r .bucket) \
  bash .terraform/modules/nativelink/scripts/verify-deployment.sh
```

If `terraform apply` or `terraform destroy` stops on a Kubernetes API error,
such as `the server is currently unable to handle the request` or `context
deadline exceeded`, run it again: it carries on from where it stopped.

## Point a build at it

The CAS load balancer is internal by default. From a machine in the VPC, or
one routed into it, `terraform output -raw cas_endpoint_command` prints a
command that returns its address. From anywhere else, forward the port through
the Kubernetes API:

```sh
kubectl -n nativelink port-forward svc/nativelink-cas 50051:50051
```

Then run a build against it:

```sh
bazel build //... \
  --remote_executor=grpc://localhost:50051 \
  --remote_cache=grpc://localhost:50051 \
  --remote_instance_name=main
```

In tier `full`, also forward `50081:50081`, which carries build events, and
add `--bes_backend=grpc://localhost:50081` and the `container-image` flag from
`bazel_flags`. The worker provisioner starts the image each action names, so
an action without one never runs. Tier `mvp` has no build-events port, and
kubectl refuses the whole port-forward if you name it.

`terraform output bazel_flags` prints the same flags with `CAS_HOST` in place
of the address. Workers run `worker_image`, `buildpack-deps:bookworm` unless you
set it, so replace it with an image that carries your toolchain.

To reach the CAS without a port-forward, set `cas_load_balancer = "public"`.
It still accepts only `api_allowed_cidrs`.

## Tiers

- **`mvp`:** the CAS and RBE scheduler, two build workers on two worker nodes,
  and the CAS on an EBS `gp3` volume.
- **`full`:** adds the Web UI, self-service API, BEP processing, Redis,
  Postgres and MongoDB, the worker provisioner, and S3 as the durable CAS.

For tier `full`, set `tier = "full"`. Its `bazel_flags` also send build events (`--bes_backend`), link results in the
UI (`UI_HOST`, from `ui_endpoint_command`) and name the worker image each
action runs in (`container-image`).

To move an `mvp` install to `full`, change `tier`, then replace the Helm
release (`nativelink` is the module block's name in the Usage example):

```sh
terraform apply -replace=module.nativelink.helm_release.nativelink
```

A plain `terraform apply` fails with `PASSWORDS ERROR`: the chart's MongoDB
creates its password only on a first install, and moving to `full` adds it to a
release that already exists. The replace uninstalls the release and installs it
again, so builds stop for a few minutes, the CAS load balancer can get a new
address, and the `mvp` cache is lost. The cluster and its nodes stay.

The [examples](https://github.com/TraceMachina/terraform-aws-nativelink/tree/main/examples)
show both tiers with explicit node sizes:
[`mvp`](https://github.com/TraceMachina/terraform-aws-nativelink/tree/main/examples/mvp) and
[`full`](https://github.com/TraceMachina/terraform-aws-nativelink/tree/main/examples/full).

## Good to know

**S3 access needs no keys.** In tier `full` the `nativelink` service account
is annotated with an IAM role scoped to the one bucket, and the CAS and all
workers run under it.

**Load balancers are NLBs** from EKS's built-in service controller, so no AWS
Load Balancer Controller is needed. An NLB has a DNS name rather than a fixed
IP, so ingress needs `ingress_domain`, with `*.<domain>` pointing at the
ingress NLB. Set `route53_zone_id` to have the module create that record.
Load balancers are internal by default; a public one (`cas_load_balancer`,
`ui_load_balancer` or `ingress_load_balancer`) accepts only
`api_allowed_cidrs`. The exception is `ingress_acme_email`, which opens the
ingress's HTTP port to everyone for Let's Encrypt. The CAS load balancer
carries gRPC and BEP only, never the scheduler's worker API.

**Pods use VPC addresses.** With the VPC CNI, pod traffic leaves from the
private subnets, so anything NativeLink must reach should allow `vpc_cidr` or
the `node_security_group_id` output.

**Workers use local NVMe by default.** With `m6id.2xlarge` and
`local_nvme = true`, the instance store disks are striped and hold the
kubelet's storage, so build trees never touch EBS. Worker CPU, memory and
scratch sizes are derived from the instance type.

**Chart source and version.** To install from a chart you've already
downloaded, set `chart_source` to its directory or `.tgz`. The module is
written against chart **1.10.2** (NativeLink **v1.10.2**); `chart_version`
selects another.

## Removing it

`terraform destroy` removes everything the module created, including the S3
bucket and the cache in it.

## Contributing

This repository is a read-only mirror, published from NativeLink's own source
tree on each release. Pull requests here can't be merged, since the next sync
would overwrite them. To report a problem or suggest a change, open an issue.

## License

Apache 2.0. See [LICENSE](https://github.com/TraceMachina/terraform-aws-nativelink/blob/main/LICENSE).
The NativeLink Enterprise chart and images are licensed separately.

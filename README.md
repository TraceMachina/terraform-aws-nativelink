# NativeLink Enterprise on Amazon EKS

A Terraform module that runs [NativeLink](https://nativelink.com) Enterprise,
a remote build cache and remote execution service, on Amazon EKS. It creates:

- a VPC with private subnets, NAT and an S3 gateway endpoint
- an EKS cluster with a system node group and a build-worker node group
- the EBS CSI driver with an encrypted `gp3` default StorageClass,
  metrics-server and, when worker autoscaling is on, the cluster autoscaler
- an S3 bucket for the cache, reached through IRSA (tier `full`)
- the NativeLink Enterprise Helm chart

## Usage

```hcl
module "nativelink" {
  source  = "TraceMachina/nativelink/aws"
  version = "~> 0.1"

  tier                     = "mvp"
  api_allowed_cidrs        = ["203.0.113.0/24"]
  nativelink_license_token = var.nativelink_license_token
}
```

The module doesn't configure providers. Configure `aws` for the region to
deploy into, and point `kubernetes` and `helm` at the cluster through the
module's `cluster_name`, `cluster_endpoint` and
`cluster_certificate_authority_data` outputs. The examples show the full setup:

| Example                          | What it deploys                                                                           |
| -------------------------------- | ----------------------------------------------------------------------------------------- |
| [`examples/mvp`](examples/mvp)   | The cache and scheduler, plus two build workers. Every image it runs is public.           |
| [`examples/full`](examples/full) | Adds the Web UI, self-service API, build event processing, the worker provisioner and S3. |

To run one:

```sh
cd examples/mvp
cp terraform.tfvars.example terraform.tfvars   # set region and CIDRs
export TF_VAR_nativelink_license_token="..."
terraform init
terraform apply
$(terraform output -raw kubeconfig_command)
../../scripts/verify-deployment.sh
```

## Requirements

- Terraform 1.7 or later, and the AWS CLI on the machine that runs it:
  the examples' `kubernetes` and `helm` providers authenticate with
  `aws eks get-token`, and the module deletes leftover EBS volumes with it on
  destroy.
- A NativeLink Enterprise license token. The chart at
  `oci://helm.nativelink.dev/nativelink` needs it at both tiers, and tier
  `full` also uses it to pull the license-gated images. To install a chart
  you've already pulled (for example, into an air-gapped network), set
  `chart_source` to its directory or `.tgz`.
- Written against chart **1.8.6** (NativeLink **v1.9.4**).

## Tiers

- **`mvp`:** the CAS and RBE scheduler, two build workers on two worker nodes,
  and the CAS on an EBS `gp3` volume.
- **`full`:** adds the Web UI, self-service API, BEP processing, Redis,
  Postgres and MongoDB, the worker provisioner, and S3 as the durable CAS.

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
`api_allowed_cidrs`. The CAS load balancer carries gRPC and BEP only, never the
scheduler's worker API.

**Pods use VPC addresses.** With the VPC CNI, pod traffic leaves from the
private subnets, so anything NativeLink must reach should allow `vpc_cidr` or
the `node_security_group_id` output.

**Workers use local NVMe by default.** With `m6id.2xlarge` and
`local_nvme = true`, the instance store disks are striped and hold the
kubelet's storage, so build trees never touch EBS. Worker CPU, memory and
scratch sizes are derived from the instance type.

**Tier `full` workers take their image from each action.** Clients must send
the `container-image` platform property; the `bazel_flags` output includes it.

## Contributing

This repository is a read-only mirror, published from NativeLink's own source
tree on each release. Pull requests here can't be merged, since the next sync
would overwrite them. To report a problem or suggest a change, open an issue.

## License

Apache 2.0. See [LICENSE](LICENSE). The NativeLink Enterprise chart and images
are licensed separately.

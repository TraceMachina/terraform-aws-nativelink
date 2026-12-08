# NativeLink Enterprise on AWS (EKS)

Terraform for running the NativeLink Enterprise Helm chart on Amazon EKS: the
VPC, NAT and an S3 gateway endpoint, an EKS cluster with system and worker
managed node groups, S3 as the durable CAS backend, and the Helm release
itself, all from one variable file. This directory is the module.

| Path                                                           | What it is                                                |
| -------------------------------------------------------------- | --------------------------------------------------------- |
| [`examples/`](examples/)                                       | `mvp` and `full` variable files to copy and fill in.      |
| [`scripts/verify-deployment.sh`](scripts/verify-deployment.sh) | Post-install verification targeting silent failure modes. |

Written against enterprise Helm chart **1.8.4** (NativeLink **v1.9.3**).

```sh
aws sso login --profile <profile>             # or any other AWS credentials
cp examples/mvp.tfvars.example mvp.tfvars     # fill in region and CIDRs
export TF_VAR_nativelink_license_token="..."
terraform init
terraform apply -var-file=mvp.tfvars
$(terraform output -raw kubeconfig_command)
./scripts/verify-deployment.sh
```

Two tiers, selected by `tier`:

- `"mvp"`: CAS + RBE scheduler, two build workers on two worker nodes,
  filesystem CAS on an EBS gp3 PVC. Every image it runs is public.
- `"full"`: adds the on-prem Web UI, self-service API, BEP ETL,
  Redis/Postgres/MongoDB, the worker provisioner, and S3 as the durable CAS
  backend.

`nativelink_license_token` is needed at **both** tiers when pulling from
`oci://helm.nativelink.dev/nativelink`, because the chart artifact is
license-gated even where the images aren't. Set `chart_source` to a local
chart directory or `.tgz` to skip the token at the `"mvp"` tier.

Requires the AWS CLI: the `kubernetes` and `helm` providers authenticate with
`aws eks get-token`, using the same credentials as Terraform.

## Things worth knowing before you read the code

**S3 access is keyless, through IRSA.** Tier `"full"` sets
`cas.cloudProvider: "aws"` and annotates the `nativelink` ServiceAccount with
an IAM role scoped to the one bucket. The CAS, static workers and provisioned
workers all run under that ServiceAccount. No access key enters the cluster,
and no CA bundle is needed: the chart's bundled roots are Amazon's.

**Load balancers are NLBs from EKS's built-in controller.** Services carry
`aws-load-balancer-type: nlb` (plus `aws-load-balancer-internal` when
`internal`), so no AWS Load Balancer Controller is installed. An NLB has a DNS
name, not a fixed IP, so ingress needs `ingress_domain`, with `*.<domain>`
pointing at the ingress NLB; `route53_zone_id` makes that record.

**EKS lacks three things AKS ships, so this module installs them:** the EBS
CSI driver (with an encrypted `gp3` default StorageClass), metrics-server, and,
when `worker_pool.autoscaling` is on, the cluster autoscaler, with the ASG tags
it needs to scale the worker group up from zero.

**Pods take VPC addresses.** With the VPC CNI, pod traffic leaves from the
private subnets, so machines NativeLink must reach should admit `vpc_cidr` or
the `node_security_group_id` output.

**Worker nodes use local NVMe by default.** `m6id.2xlarge` with
`local_nvme = true` stripes the instance store and puts the kubelet's disk on
it, so build trees never touch EBS. Worker pod CPU, memory and scratch sizes
are derived from the instance type.

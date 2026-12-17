# Full example: NativeLink on Amazon EKS

Tier `full`: everything in `mvp`, plus the Web UI, self-service API, BEP ETL,
Redis, Postgres and MongoDB, the worker provisioner, and S3 as the CAS backend,
reached through IRSA with no access keys.

## Run it

```sh
cp terraform.tfvars.example terraform.tfvars   # set region
export TF_VAR_nativelink_license_token="..."
export TF_VAR_api_allowed_cidrs="[\"$(curl -4 -s https://ipinfo.io/ip)/32\"]"   # or set it in terraform.tfvars
terraform init
terraform apply
```

What you need before you start, and how to check the deployment afterwards,
are in the [module README](https://github.com/TraceMachina/terraform-aws-nativelink#readme).

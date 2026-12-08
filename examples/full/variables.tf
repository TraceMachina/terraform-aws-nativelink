variable "region" {
  description = "AWS region, e.g. us-east-2."
  type        = string
}

variable "aws_profile" {
  description = "AWS CLI profile. Empty uses the default credential chain."
  type        = string
  default     = ""
}

variable "api_allowed_cidrs" {
  description = "CIDRs allowed to reach the public EKS API endpoint, e.g. your office or VPN egress."
  type        = list(string)
}

variable "nativelink_license_token" {
  description = "NativeLink Enterprise license token. Pass it through TF_VAR_nativelink_license_token."
  type        = string
  sensitive   = true
}

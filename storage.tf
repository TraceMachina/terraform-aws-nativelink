# ─────────────────────────────────────────────────────────────────────────────
# S3 as the durable CAS backend (tier = "full").
#
# cas.cloudProvider = "aws" with cas.aws.{region,s3Bucket,s3StoreNumShards}.
# Access is keyless through IRSA: the `nativelink` ServiceAccount, which the
# CAS and every worker pod (static or provisioned) run under, is annotated
# with an IAM role scoped to this one bucket. No access key enters the
# cluster.
#
# The chart's bundled ca-certs Secret already carries the Amazon roots S3
# presents, so no CA bundle is needed here.
# ─────────────────────────────────────────────────────────────────────────────

locals {
  is_full = var.tier == "full"

  bucket_name = var.s3_bucket_name != "" ? var.s3_bucket_name : "${var.name_prefix}-cas-${data.aws_caller_identity.current.account_id}-${local.region}"
}

resource "aws_s3_bucket" "cas" {
  count = local.is_full ? 1 : 0

  bucket = local.bucket_name
  # A build cache holds only reproducible blobs.
  force_destroy = var.s3_force_destroy
}

resource "aws_s3_bucket_ownership_controls" "cas" {
  count = local.is_full ? 1 : 0

  bucket = aws_s3_bucket.cas[0].id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "cas" {
  count = local.is_full ? 1 : 0

  bucket                  = aws_s3_bucket.cas[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "cas" {
  count = local.is_full ? 1 : 0

  bucket = aws_s3_bucket.cas[0].id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = var.s3_kms_key_arn != "" ? "aws:kms" : "AES256"
      kms_master_key_id = var.s3_kms_key_arn != "" ? var.s3_kms_key_arn : null
    }
    bucket_key_enabled = var.s3_kms_key_arn != ""
  }
}

# Objects expire this many days after they were written, so the cache does
# not grow without bound. 0 keeps everything.
resource "aws_s3_bucket_lifecycle_configuration" "cas" {
  count = local.is_full ? 1 : 0

  bucket = aws_s3_bucket.cas[0].id

  rule {
    id     = "cas"
    status = "Enabled"
    filter {}

    dynamic "expiration" {
      for_each = var.s3_object_expiry_days > 0 ? [1] : []
      content {
        days = var.s3_object_expiry_days
      }
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

# ── IRSA ─────────────────────────────────────────────────────────────────────

resource "aws_iam_role" "cas" {
  count = local.is_full ? 1 : 0

  name = "${var.name_prefix}-cas"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = module.eks.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = { StringEquals = {
        "${module.eks.oidc_provider}:sub" = "system:serviceaccount:${var.kubernetes_namespace}:nativelink"
        "${module.eks.oidc_provider}:aud" = "sts.amazonaws.com"
      } }
    }]
  })
}

resource "aws_iam_role_policy" "cas_s3" {
  count = local.is_full ? 1 : 0

  name = "cas-bucket"
  role = aws_iam_role.cas[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:GetBucketLocation", "s3:ListBucketMultipartUploads"]
        Resource = [aws_s3_bucket.cas[0].arn]
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
        Resource = ["${aws_s3_bucket.cas[0].arn}/*"]
      },
      ], var.s3_kms_key_arn != "" ? [{
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = [var.s3_kms_key_arn]
    }] : [])
  })
}

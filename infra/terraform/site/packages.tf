# Private site bucket.
# 1. Package source for the patch pipeline (step 6). Only packages the pipeline uploads here can reach the
#    servers. The Windows servers get NO S3 permissions: for each install the pipeline hands a server a
#    presigned link that expires after 15 minutes, and the server checks the package's SHA-256 hash first.
# 2. site/: the Linux host's stack and integration service files (linux.tf). Only the Linux host can read
#    them, and only that folder.

resource "aws_s3_bucket" "packages" {
  bucket_prefix = "${lower(var.site_name)}-packages-"
  force_destroy = true # lab only: terraform destroy also deletes the packages (ADR-007, build to test)
}

resource "aws_s3_bucket_public_access_block" "packages" {
  bucket                  = aws_s3_bucket.packages.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Keeps every uploaded version of a package, so an overwritten package can be recovered.
resource "aws_s3_bucket_versioning" "packages" {
  bucket = aws_s3_bucket.packages.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "packages" {
  bucket = aws_s3_bucket.packages.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Refuse any request that is not encrypted in transit (HTTPS).
resource "aws_s3_bucket_policy" "packages_tls_only" {
  bucket = aws_s3_bucket.packages.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.packages.arn, "${aws_s3_bucket.packages.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.packages]
}

locals {
  fn_name     = "${var.project}-site"
  fn_boundary = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/${var.project}-site-fn-boundary"
}

# The zip is built during plan, but the apply job runs on a fresh runner
# from the saved plan. So the zip bytes go into the plan through the S3
# object below, and the function reads its code from S3.
data "archive_file" "fn" {
  type        = "zip"
  source_file = "${path.module}/fn/handler.py"
  output_path = "${path.module}/.build/site-fn.zip"
}

resource "aws_s3_object" "fn" {
  bucket         = aws_s3_bucket.site.id
  key            = "fn/site-fn.zip"
  content_base64 = filebase64(data.archive_file.fn.output_path)
  content_type   = "application/zip"
}

data "aws_iam_policy_document" "fn_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

# The apply role can only create this role with the boundary from bootstrap,
# so the role can never get more than read index.html and write its logs.
resource "aws_iam_role" "fn" {
  name                 = "${local.fn_name}-fn"
  assume_role_policy   = data.aws_iam_policy_document.fn_trust.json
  permissions_boundary = local.fn_boundary
}

data "aws_iam_policy_document" "fn" {
  statement {
    sid       = "ReadPage"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.site.arn}/index.html"]
  }
  statement {
    sid       = "WriteLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.fn.arn}:*"]
  }
}

resource "aws_iam_role_policy" "fn" {
  name   = "site"
  role   = aws_iam_role.fn.id
  policy = data.aws_iam_policy_document.fn.json
}

resource "aws_cloudwatch_log_group" "fn" {
  #checkov:skip=CKV_AWS_338:Access logs for a demo page. Two weeks is enough.
  #checkov:skip=CKV_AWS_158:No sensitive data in these logs. KMS would add a key policy for CloudWatch Logs.
  name              = "/aws/lambda/${local.fn_name}"
  retention_in_days = 14
}

resource "aws_lambda_function" "site" {
  #checkov:skip=CKV_AWS_50:One S3 read per request, nothing worth tracing.
  #checkov:skip=CKV_AWS_115:The account limit is 10, so no concurrency can be reserved.
  #checkov:skip=CKV_AWS_116:Only called synchronously through the function URL. A DLQ never receives anything.
  #checkov:skip=CKV_AWS_117:Only talks to S3. A VPC would need an S3 endpoint and adds nothing here.
  #checkov:skip=CKV_AWS_173:The only variable is the bucket name. No secrets.
  #checkov:skip=CKV_AWS_272:Code comes from this repo through the approved plan. No signing profile for a demo.
  function_name     = local.fn_name
  description       = "Serves index.html from the private site bucket"
  role              = aws_iam_role.fn.arn
  runtime           = "python3.13"
  handler           = "handler.handler"
  architectures     = ["arm64"]
  memory_size       = 128
  timeout           = 5
  s3_bucket         = aws_s3_object.fn.bucket
  s3_key            = aws_s3_object.fn.key
  s3_object_version = aws_s3_object.fn.version_id
  source_code_hash  = data.archive_file.fn.output_base64sha256

  environment {
    variables = {
      SITE_BUCKET = aws_s3_bucket.site.id
    }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.fn.name
  }

  depends_on = [aws_iam_role_policy.fn]
}

resource "aws_lambda_function_url" "site" {
  #checkov:skip=CKV_AWS_258:This is a public web page, so the URL takes anonymous requests.
  function_name      = aws_lambda_function.site.function_name
  authorization_type = "NONE"
}

# Since October 2025 a public function URL needs both permissions.
# The second one only works through the URL, not a direct Invoke call.
resource "aws_lambda_permission" "url" {
  #checkov:skip=CKV_AWS_301:Public on purpose. Limited to the function URL with auth type NONE.
  statement_id           = "PublicFunctionUrl"
  action                 = "lambda:InvokeFunctionUrl"
  function_name          = aws_lambda_function.site.function_name
  principal              = "*"
  function_url_auth_type = "NONE"
}

resource "aws_lambda_permission" "invoke" {
  #checkov:skip=CKV_AWS_301:Public on purpose. Only valid when the call comes through the function URL.
  statement_id             = "PublicInvokeViaUrl"
  action                   = "lambda:InvokeFunction"
  function_name            = aws_lambda_function.site.function_name
  principal                = "*"
  invoked_via_function_url = true
}

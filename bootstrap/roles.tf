locals {
  account_id  = data.aws_caller_identity.current.account_id
  site_bucket = "arn:aws:s3:::${var.project}-site-${local.account_id}"
  state_arn   = aws_s3_bucket.state.arn
  token       = "token.actions.githubusercontent.com"

  fn_arn        = "arn:aws:lambda:${var.region}:${local.account_id}:function:${var.project}-site"
  fn_role_arn   = "arn:aws:iam::${local.account_id}:role/${var.project}-site-fn"
  fn_log_group  = "arn:aws:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/${var.project}-site"
  all_log_group = "arn:aws:logs:${var.region}:${local.account_id}:log-group:*"
}

# ---------- Trust policies ----------

# Plan role: pull requests and pushes to main. Never the environment.
data "aws_iam_policy_document" "plan_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.token}:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.token}:sub"
      values   = [local.sub_pull_request, local.sub_main]
    }
  }
}

# Apply role: only jobs in the production environment, running on main.
data "aws_iam_policy_document" "apply_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.token}:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.token}:sub"
      values   = [local.sub_environment]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.token}:ref"
      values   = ["refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "plan" {
  name                 = "${var.project}-plan"
  description          = "Terraform plan from pull requests and main. Read-only."
  assume_role_policy   = data.aws_iam_policy_document.plan_trust.json
  max_session_duration = 3600
}

resource "aws_iam_role" "apply" {
  name                 = "${var.project}-apply"
  description          = "Terraform apply from the approved production environment."
  assume_role_policy   = data.aws_iam_policy_document.apply_trust.json
  max_session_duration = 3600
}

# ---------- Boundary for the role that infra/ creates ----------

# The apply role can create the function's role only with this boundary
# attached. Whatever inline policy it writes, the function can never do
# more than read the page and write its own logs.
data "aws_iam_policy_document" "fn_boundary" {
  statement {
    sid       = "ReadSite"
    actions   = ["s3:GetObject"]
    resources = ["${local.site_bucket}/*"]
  }
  statement {
    sid       = "OwnLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${local.fn_log_group}:*"]
  }
}

resource "aws_iam_policy" "fn_boundary" {
  name        = "${var.project}-site-fn-boundary"
  description = "Permissions boundary for the site function role"
  policy      = data.aws_iam_policy_document.fn_boundary.json
}

# ---------- Shared pieces ----------

data "aws_iam_policy_document" "state_common" {
  statement {
    sid       = "ListStateBucket"
    actions   = ["s3:ListBucket"]
    resources = [local.state_arn]
  }
  statement {
    sid       = "ReadState"
    actions   = ["s3:GetObject"]
    resources = ["${local.state_arn}/${local.state_key}"]
  }
  statement {
    sid       = "StateLockFile"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${local.state_arn}/${local.state_key}.tflock"]
  }
}

# Read access both roles need to refresh the workload.
data "aws_iam_policy_document" "read_workload" {
  statement {
    sid = "ReadSiteBucket"
    actions = [
      "s3:GetBucket*",
      "s3:GetEncryptionConfiguration",
      "s3:GetLifecycleConfiguration",
      "s3:GetAccelerateConfiguration",
      "s3:GetReplicationConfiguration",
      "s3:GetObject",
      "s3:GetObjectTagging",
      "s3:GetObjectVersion",
      "s3:ListBucket",
    ]
    resources = [local.site_bucket, "${local.site_bucket}/*"]
  }

  statement {
    sid       = "ReadFunction"
    actions   = ["lambda:Get*", "lambda:List*"]
    resources = [local.fn_arn]
  }

  statement {
    sid = "ReadFunctionRole"
    actions = [
      "iam:GetRole",
      "iam:GetRolePolicy",
      "iam:ListRolePolicies",
      "iam:ListAttachedRolePolicies",
    ]
    resources = [local.fn_role_arn]
  }

  statement {
    sid       = "ReadLogGroups"
    actions   = ["logs:DescribeLogGroups"]
    resources = [local.all_log_group]
  }

  statement {
    sid       = "ReadOwnLogGroupTags"
    actions   = ["logs:ListTagsForResource", "logs:ListTagsLogGroup"]
    resources = [local.fn_log_group, "${local.fn_log_group}:*"]
  }

  # Only needed until the old CloudFront resources are gone from state.
  statement {
    sid = "ReadOldCloudFront"
    actions = [
      "cloudfront:GetOriginAccessControl",
      "cloudfront:GetResponseHeadersPolicy",
    ]
    resources = ["*"]
  }
}

# ---------- Plan role ----------

data "aws_iam_policy_document" "plan" {
  source_policy_documents = [
    data.aws_iam_policy_document.state_common.json,
    data.aws_iam_policy_document.read_workload.json,
  ]

  statement {
    sid       = "UploadSavedPlans"
    actions   = ["s3:PutObject"]
    resources = ["${local.state_arn}/${local.plans_prefix}*"]
  }
}

resource "aws_iam_role_policy" "plan" {
  name   = "plan"
  role   = aws_iam_role.plan.id
  policy = data.aws_iam_policy_document.plan.json
}

# ---------- Apply role ----------

data "aws_iam_policy_document" "apply" {
  source_policy_documents = [
    data.aws_iam_policy_document.state_common.json,
    data.aws_iam_policy_document.read_workload.json,
  ]

  statement {
    sid       = "WriteState"
    actions   = ["s3:PutObject"]
    resources = ["${local.state_arn}/${local.state_key}"]
  }

  statement {
    sid       = "ReadSavedPlans"
    actions   = ["s3:GetObject"]
    resources = ["${local.state_arn}/${local.plans_prefix}*"]
  }

  statement {
    sid       = "ManageSiteBucket"
    actions   = ["s3:*"]
    resources = [local.site_bucket, "${local.site_bucket}/*"]
  }

  statement {
    sid = "ManageFunction"
    actions = [
      "lambda:CreateFunction",
      "lambda:UpdateFunctionCode",
      "lambda:UpdateFunctionConfiguration",
      "lambda:DeleteFunction",
      "lambda:CreateFunctionUrlConfig",
      "lambda:UpdateFunctionUrlConfig",
      "lambda:DeleteFunctionUrlConfig",
      "lambda:AddPermission",
      "lambda:RemovePermission",
      "lambda:TagResource",
      "lambda:UntagResource",
    ]
    resources = [local.fn_arn]
  }

  # Role changes that could add permissions need the boundary on the role.
  statement {
    sid       = "CreateBoundedFunctionRole"
    actions   = ["iam:CreateRole", "iam:PutRolePolicy"]
    resources = [local.fn_role_arn]
    condition {
      test     = "StringEquals"
      variable = "iam:PermissionsBoundary"
      values   = [aws_iam_policy.fn_boundary.arn]
    }
  }

  statement {
    sid = "ManageFunctionRole"
    actions = [
      "iam:DeleteRole",
      "iam:DeleteRolePolicy",
      "iam:TagRole",
      "iam:UntagRole",
      "iam:ListInstanceProfilesForRole",
    ]
    resources = [local.fn_role_arn]
  }

  statement {
    sid       = "PassFunctionRoleToLambda"
    actions   = ["iam:PassRole"]
    resources = [local.fn_role_arn]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["lambda.amazonaws.com"]
    }
  }

  statement {
    sid       = "KeepTheBoundary"
    effect    = "Deny"
    actions   = ["iam:DeleteRolePermissionsBoundary", "iam:PutRolePermissionsBoundary"]
    resources = ["*"]
  }

  statement {
    sid = "ManageOwnLogGroup"
    actions = [
      "logs:CreateLogGroup",
      "logs:DeleteLogGroup",
      "logs:PutRetentionPolicy",
      "logs:DeleteRetentionPolicy",
      "logs:TagResource",
      "logs:UntagResource",
      "logs:TagLogGroup",
      "logs:UntagLogGroup",
    ]
    resources = [local.fn_log_group, "${local.fn_log_group}:*"]
  }

  # Only needed until the old CloudFront resources are gone from state.
  statement {
    sid = "DeleteOldCloudFront"
    actions = [
      "cloudfront:DeleteOriginAccessControl",
      "cloudfront:DeleteResponseHeadersPolicy",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "apply" {
  name   = "apply"
  role   = aws_iam_role.apply.id
  policy = data.aws_iam_policy_document.apply.json
}

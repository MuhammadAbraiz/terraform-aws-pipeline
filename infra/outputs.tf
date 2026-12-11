output "site_url" {
  value = trimsuffix(aws_lambda_function_url.site.function_url, "/")
}

import os

import boto3

s3 = boto3.client("s3")
BUCKET = os.environ["SITE_BUCKET"]

# The same headers the CloudFront response headers policy used to add.
HEADERS = {
    "Strict-Transport-Security": "max-age=63072000; includeSubDomains; preload",
    "Content-Security-Policy": (
        "default-src 'none'; style-src 'unsafe-inline'; img-src 'self'; "
        "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
    ),
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "strict-origin-when-cross-origin",
    "Cache-Control": "no-cache",
}


def reply(status, body, content_type, extra=None):
    headers = {**HEADERS, "Content-Type": content_type, **(extra or {})}
    return {"statusCode": status, "headers": headers, "body": body}


def handler(event, context):
    method = event.get("requestContext", {}).get("http", {}).get("method", "GET")
    path = event.get("rawPath", "/")

    if method not in ("GET", "HEAD"):
        return reply(405, "Method not allowed\n", "text/plain; charset=utf-8", {"Allow": "GET, HEAD"})
    if path not in ("/", "/index.html"):
        return reply(404, "Not found\n", "text/plain; charset=utf-8")

    page = s3.get_object(Bucket=BUCKET, Key="index.html")["Body"].read().decode("utf-8")
    return reply(200, "" if method == "HEAD" else page, "text/html; charset=utf-8")

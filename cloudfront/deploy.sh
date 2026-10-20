#!/usr/bin/env bash
# Deploys the CloudFront speed test. Requires the AWS CLI v2 with credentials configured, and curl.
#
#   ./deploy.sh
#   ALLOW="203.0.113.0/22, 198.51.100.0/24, 2001:db8::/32" ./deploy.sh
#
# Settings (environment):
#   STACK_NAME      cf-speedtest
#   AWS_REGION      us-east-1 (must be us-east-1 when ALLOW is set: CloudFront's WAF lives there)
#   ALLOW           comma-separated CIDRs allowed to test, IPv4 and/or IPv6 (blank = anyone)
#   DOWNLOAD_SIZES  "500MB 2GB 10GB"  sizes of the TR-143 download files
set -euo pipefail

STACK_NAME="${STACK_NAME:-cf-speedtest}"
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
ALLOW="${ALLOW:-}"
DOWNLOAD_SIZES="${DOWNLOAD_SIZES:-500MB 2GB 10GB}"
cd "$(dirname "$0")"

# ---- split ALLOW into IPv4 and IPv6 lists ----
ALLOW_V4=""; ALLOW_V6=""
IFS=',' read -ra cidrs <<< "$ALLOW"
for c in "${cidrs[@]}"; do
  c="$(echo "$c" | tr -d '[:space:]')"
  [ -z "$c" ] && continue
  case "$c" in */*) ;; *:*) c="$c/128" ;; *) c="$c/32" ;; esac
  case "$c" in *:*) ALLOW_V6="${ALLOW_V6:+$ALLOW_V6,}$c" ;; *) ALLOW_V4="${ALLOW_V4:+$ALLOW_V4,}$c" ;; esac
done
if [ -n "$ALLOW" ] && [ "$REGION" != "us-east-1" ]; then
  echo "ALLOW needs the stack in us-east-1 (AWS WAF for CloudFront only exists there)." >&2
  exit 1
fi

echo "==> Deploying stack $STACK_NAME in $REGION (first deploy takes ~5 min)"
aws cloudformation deploy \
  --region "$REGION" \
  --stack-name "$STACK_NAME" \
  --template-file template.yaml \
  --no-fail-on-empty-changeset \
  --parameter-overrides "AllowIPv4=$ALLOW_V4" "AllowIPv6=$ALLOW_V6"

output() {
  aws cloudformation describe-stacks --region "$REGION" --stack-name "$STACK_NAME" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
}
BUCKET="$(output BucketName)"
DIST_ID="$(output DistributionId)"
URL="$(output SpeedTestUrl)"
HOST="${URL#https://}"; HOST="${HOST%/}"

bytes() {  # 500MB -> 524288000
  local n="${1%%[A-Za-z]*}" u="${1##*[0-9]}"
  case "${u^^}" in GB) echo $((n * 1024 ** 3)) ;; MB) echo $((n * 1024 ** 2)) ;; KB) echo $((n * 1024)) ;; *) echo "$n" ;; esac
}
s3_size() {
  aws s3api head-object --region "$REGION" --bucket "$BUCKET" --key "$1" \
    --query ContentLength --output text 2>/dev/null || echo 0
}
put_random() {  # key size: streams random bytes into S3 unless an object of that size is already there
  local key="$1" size; size="$(bytes "$2")"
  if [ "$(s3_size "$key")" = "$size" ]; then echo "    $key already there"; return; fi
  echo "    $key ($2, streaming random data, this can take a while for big files)"
  head -c "$size" /dev/urandom | aws s3 cp - "s3://$BUCKET/$key" --region "$REGION" --only-show-errors \
    --expected-size "$size" --content-type application/octet-stream --cache-control "public, max-age=31536000"
}

echo "==> Uploading files to s3://$BUCKET"
for s in $DOWNLOAD_SIZES; do put_random "download/$s.bin" "$s"; done
put_random "25MB.bin" 25MB
printf 'pong' | aws s3 cp - "s3://$BUCKET/ping.txt" --region "$REGION" --only-show-errors \
  --content-type text/plain --cache-control "public, max-age=31536000"
aws s3 cp site/index.html "s3://$BUCKET/index.html" --region "$REGION" --only-show-errors \
  --content-type "text/html; charset=utf-8" --cache-control "public, max-age=60"
aws cloudfront create-invalidation --distribution-id "$DIST_ID" --paths "/index.html" >/dev/null

echo "==> Self-test over plain HTTP"
FIRST="$(echo $DOWNLOAD_SIZES | awk '{print $1}')"
if [ -n "$ALLOW" ]; then
  echo "    skipped (ALLOW is set; run the curl checks in README.md from an allowed address)"
else
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 -r 0-1048575 "http://$HOST/download/$FIRST.bin")"
  echo "    download: HTTP $code"
  code="$(head -c 10000000 /dev/urandom | curl -s -o /dev/null -w '%{http_code}' --max-time 60 \
    -X PUT --data-binary @- "http://$HOST/upload")"
  echo "    upload (10 MB PUT): HTTP $code"
fi

LAST="$(echo $DOWNLOAD_SIZES | awk '{print $NF}')"
cat <<EOF

Browser test:     $URL
TR-143 download:  http://$HOST/download/$LAST.bin   (also: $(for s in $DOWNLOAD_SIZES; do printf '%s.bin ' "$s"; done))
TR-143 upload:    http://$HOST/upload   (HTTP PUT)

For ACS Settings -> Speed test servers:
SEI-CloudFront | http://$HOST/download/$LAST.bin | http://$HOST/upload
EOF

#!/usr/bin/env bash
# Deploys the CloudFront speed test. Requires the AWS CLI v2 with credentials configured.
#   STACK_NAME=cf-speedtest AWS_REGION=us-east-1 ./deploy.sh
set -euo pipefail

STACK_NAME="${STACK_NAME:-cf-speedtest}"
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
cd "$(dirname "$0")"

echo "==> Deploying stack $STACK_NAME in $REGION (first deploy takes ~5 min)"
aws cloudformation deploy \
  --region "$REGION" \
  --stack-name "$STACK_NAME" \
  --template-file template.yaml \
  --capabilities CAPABILITY_IAM \
  --no-fail-on-empty-changeset

output() {
  aws cloudformation describe-stacks --region "$REGION" --stack-name "$STACK_NAME" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text
}
BUCKET="$(output BucketName)"
DIST_ID="$(output DistributionId)"
URL="$(output SpeedTestUrl)"

echo "==> Generating test files"
mkdir -p build
[ -f build/25MB.bin ] || head -c $((25 * 1024 * 1024)) /dev/urandom > build/25MB.bin
printf 'pong' > build/ping.txt

echo "==> Uploading to s3://$BUCKET"
aws s3 cp site/index.html "s3://$BUCKET/index.html" --region "$REGION" \
  --content-type "text/html; charset=utf-8" --cache-control "public, max-age=60"
aws s3 cp build/ping.txt "s3://$BUCKET/ping.txt" --region "$REGION" \
  --content-type "text/plain" --cache-control "public, max-age=31536000"
aws s3 cp build/25MB.bin "s3://$BUCKET/25MB.bin" --region "$REGION" \
  --content-type "application/octet-stream" --cache-control "public, max-age=31536000"

echo "==> Invalidating index.html"
aws cloudfront create-invalidation --distribution-id "$DIST_ID" --paths "/index.html" >/dev/null

echo
echo "Speed test: $URL"

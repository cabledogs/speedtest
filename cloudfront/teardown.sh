#!/usr/bin/env bash
# Empties the bucket and deletes the stack.
set -euo pipefail

STACK_NAME="${STACK_NAME:-cf-speedtest}"
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"

BUCKET="$(aws cloudformation describe-stacks --region "$REGION" --stack-name "$STACK_NAME" \
  --query "Stacks[0].Outputs[?OutputKey=='BucketName'].OutputValue" --output text)"

echo "==> Emptying s3://$BUCKET"
aws s3 rm "s3://$BUCKET" --recursive --region "$REGION"

echo "==> Deleting stack $STACK_NAME (CloudFront disable/delete takes several minutes)"
aws cloudformation delete-stack --region "$REGION" --stack-name "$STACK_NAME"
aws cloudformation wait stack-delete-complete --region "$REGION" --stack-name "$STACK_NAME"
echo "Done."

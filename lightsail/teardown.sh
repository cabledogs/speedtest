#!/usr/bin/env bash
# Deletes the Lightsail speed test server and releases its static IP (the ACS URLs stop working).
set -euo pipefail

NAME="${NAME:-sei-speedtest}"
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"

read -r -p "Delete Lightsail instance $NAME and static IP $NAME-ip in $REGION? [y/N] " yes
[ "$yes" = y ] || [ "$yes" = Y ] || exit 1

aws lightsail --region "$REGION" release-static-ip --static-ip-name "$NAME-ip" >/dev/null 2>&1 || true
aws lightsail --region "$REGION" delete-instance --instance-name "$NAME" >/dev/null
echo "Deleted."

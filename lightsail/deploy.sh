#!/usr/bin/env bash
# Creates the SEI TR-143 speed test server on Amazon Lightsail: a fixed monthly price with data transfer
# included, a static IP, and TCP 80 + UDP 8007 open. Needs the AWS CLI v2 with credentials, and curl.
# Safe to run again: existing pieces are kept.
#
#   ALLOW="203.0.113.0/22, 198.51.100.0/24, 2001:db8::/32" ./deploy.sh
#
# Settings (environment):
#   ALLOW        customer CIDRs allowed to test, IPv4 and/or IPv6 (blank = anyone on the internet)
#   NAME         sei-speedtest          Lightsail instance name (the static IP is NAME-ip)
#   AWS_REGION   us-east-1              N. Virginia (Ashburn, Washington DC metro)
#   SIZE         micro                  nano | micro | small | medium | large  (see README.md)
#   BRANCH       main                   branch of the repo the server installs from
set -euo pipefail

ALLOW="${ALLOW:-}"
NAME="${NAME:-sei-speedtest}"
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
ZONE="${ZONE:-${REGION}a}"
SIZE="${SIZE:-micro}"
BRANCH="${BRANCH:-main}"
REPO="https://github.com/cabledogs/speedtest"
IP_NAME="$NAME-ip"

say() { printf '\033[1m==> %s\033[0m\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
lsail() { aws lightsail --region "$REGION" "$@"; }

# ALLOW goes into the boot script, so only CIDR characters are accepted.
[[ "$ALLOW" =~ ^[0-9A-Fa-f:./,\ ]*$ ]] || die "ALLOW may only contain IP ranges, e.g. \"203.0.113.0/22, 2001:db8::/32\""
[[ "$BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]] || die "bad BRANCH"
case "$SIZE" in nano) RAM=0.5 ;; micro) RAM=1.0 ;; small) RAM=2.0 ;; medium) RAM=4.0 ;; large) RAM=8.0 ;;
  *) die "SIZE must be nano, micro, small, medium or large" ;; esac
[ "$REGION" = us-east-1 ] || echo "Note: us-east-1 (Ashburn, Washington DC metro) is the only US Lightsail region in an FCC-designated IXP city."
[ -n "$ALLOW" ] || echo "Warning: ALLOW is blank, so anyone on the internet can use this server's data allowance."

# ---- instance -----------------------------------------------------------------------------------
if lsail get-instance --instance-name "$NAME" >/dev/null 2>&1; then
  say "Instance $NAME already exists, keeping it"
else
  BUNDLE="${BUNDLE:-$(lsail get-bundles --query "bundles[?isActive && ramSizeInGb==\`$RAM\` && contains(supportedPlatforms, 'LINUX_UNIX') && !contains(bundleId, 'ipv6')] | [0].bundleId" --output text)}"
  BLUEPRINT="${BLUEPRINT:-$(lsail get-blueprints --query "blueprints[?isActive && starts_with(blueprintId, 'ubuntu_24')] | [0].blueprintId" --output text)}"
  [ -n "$BUNDLE" ] && [ "$BUNDLE" != None ] || die "no Lightsail bundle with ${RAM} GB RAM in $REGION (set BUNDLE= by hand; list: aws lightsail get-bundles)"
  [ -n "$BLUEPRINT" ] && [ "$BLUEPRINT" != None ] || die "no Ubuntu 24.04 image in $REGION (set BLUEPRINT= by hand; list: aws lightsail get-blueprints)"

  # Runs as root on first boot: fetch the repo and run the normal installer.
  USER_DATA="#!/bin/bash
exec > /var/log/sei-speedtest-install.log 2>&1
set -eux
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq git curl ca-certificates
rm -rf /opt/sei-speedtest-src
git clone --depth 1 -b '$BRANCH' '$REPO' /opt/sei-speedtest-src
/opt/sei-speedtest-src/install.sh --allow '$ALLOW'
"
  say "Creating $NAME in $ZONE ($BUNDLE, $BLUEPRINT)"
  lsail create-instances --instance-names "$NAME" --availability-zone "$ZONE" \
    --bundle-id "$BUNDLE" --blueprint-id "$BLUEPRINT" --ip-address-type dualstack \
    --user-data "$USER_DATA" --tags key=app,value=sei-speedtest >/dev/null
fi

say "Waiting for the instance to start"
for _ in $(seq 1 60); do
  [ "$(lsail get-instance-state --instance-name "$NAME" --query state.name --output text)" = running ] && break
  sleep 5
done

# ---- static IP: the address in the ACS never changes (free while attached) ----------------------
if ! lsail get-static-ip --static-ip-name "$IP_NAME" >/dev/null 2>&1; then
  say "Allocating static IP $IP_NAME"
  lsail allocate-static-ip --static-ip-name "$IP_NAME" >/dev/null
fi
if [ "$(lsail get-static-ip --static-ip-name "$IP_NAME" --query staticIp.attachedTo --output text)" != "$NAME" ]; then
  lsail attach-static-ip --static-ip-name "$IP_NAME" --instance-name "$NAME" >/dev/null
fi
IP="$(lsail get-static-ip --static-ip-name "$IP_NAME" --query staticIp.ipAddress --output text)"

# ---- firewall: SSH, HTTP tests, UDP Echo Plus. The server itself enforces ALLOW. ------------------
say "Opening TCP 22, TCP 80 and UDP 8007"
lsail put-instance-public-ports --instance-name "$NAME" --port-infos '[
  {"fromPort": 22,   "toPort": 22,   "protocol": "tcp", "cidrs": ["0.0.0.0/0"], "ipv6Cidrs": ["::/0"]},
  {"fromPort": 80,   "toPort": 80,   "protocol": "tcp", "cidrs": ["0.0.0.0/0"], "ipv6Cidrs": ["::/0"]},
  {"fromPort": 8007, "toPort": 8007, "protocol": "udp", "cidrs": ["0.0.0.0/0"], "ipv6Cidrs": ["::/0"]}]' >/dev/null

# ---- wait for the installer to finish -------------------------------------------------------------
say "Waiting for the speed test service on $IP (first boot takes 2-5 minutes)"
for _ in $(seq 1 120); do
  [ "$(curl -s --max-time 3 "http://$IP/health" 2>/dev/null)" = ok ] && break
  sleep 5
done
[ "$(curl -s --max-time 3 "http://$IP/health" 2>/dev/null)" = ok ] || die "no answer from http://$IP/health after 10 minutes.
  Look at the install log: Lightsail console -> $NAME -> Connect using SSH, then: sudo cat /var/log/sei-speedtest-install.log"

cat <<EOF

$(say "Ready")
  Server:     $NAME in $ZONE, static IP $IP
  Allowed:    ${ALLOW:-anyone}

  Put this in ACS Settings -> Speed test servers:
    SEI-IXP | http://$IP/download/10GB.bin | http://$IP/upload

  Latency (UDP Echo Plus): $IP port 8007

  Check it the way a gateway uses it, from an allowed address:
    ../check.sh $IP
EOF

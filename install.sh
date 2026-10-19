#!/usr/bin/env bash
# One-command install of the SEI TR-143 test server on a fresh cloud server (Ubuntu 22.04+/Debian 12+).
# Safe to run again: it updates the program and keeps your settings.
#
#   git clone https://github.com/cabledogs/speedtest && cd speedtest
#   sudo ./install.sh --allow "203.0.113.0/22, 2001:db8::/32"     # your customer IP ranges (recommended)
#
# Options:  --allow "<CIDRs>"   only these client ranges may test (default: anyone)
#           --http-port N       default 80
#           --udp-port N        UDP Echo Plus port for latency tests, default 8007 (0 = off)
#           --no-firewall       don't touch ufw/firewalld
#           --uninstall
set -euo pipefail

APP_DIR=/opt/sei-speedtest
ENV_FILE=/etc/sei-speedtest.env
UNIT=/etc/systemd/system/sei-speedtest.service
SYSCTL=/etc/sysctl.d/90-sei-speedtest.conf
SRC_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ALLOW_SET=; HTTP_PORT_SET=; UDP_PORT_SET=; FIREWALL=1

say() { printf '\033[1m==> %s\033[0m\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --allow) ALLOW_SET=1; ALLOW_VAL=${2-}; shift 2 ;;
    --http-port) HTTP_PORT_SET=${2:?}; shift 2 ;;
    --udp-port) UDP_PORT_SET=${2:?}; shift 2 ;;
    --no-firewall) FIREWALL=0; shift ;;
    --uninstall)
      [ "$(id -u)" = 0 ] || die "run as root (sudo)"
      systemctl disable --now sei-speedtest 2>/dev/null || true
      rm -f "$UNIT" "$SYSCTL"; rm -rf "$APP_DIR"; systemctl daemon-reload
      echo "Removed. Settings kept in $ENV_FILE (delete it by hand if you want)."; exit 0 ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) die "unknown option $1 (see --help)" ;;
  esac
done

[ "$(id -u)" = 0 ] || die "run as root (sudo ./install.sh)"
[ -f "$SRC_DIR/server.js" ] || die "server.js not found next to install.sh"
command -v apt-get >/dev/null || die "this installer supports Debian/Ubuntu (apt). On other systems run server.js with Node 18+ by hand."

# ---- Node.js 18+ ------------------------------------------------------------------------------
node_ok() { command -v node >/dev/null && [ "$(node -p 'process.versions.node.split(".")[0]')" -ge 18 ]; }
if ! node_ok; then
  say "Installing Node.js"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq curl ca-certificates nodejs >/dev/null || true
  if ! node_ok; then   # distro Node too old: use NodeSource 22.x
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash - >/dev/null
    apt-get install -y -qq nodejs >/dev/null
  fi
fi
node_ok || die "could not install Node.js 18+"
command -v curl >/dev/null || apt-get install -y -qq curl >/dev/null
say "Node.js $(node -v)"

# ---- program + settings ---------------------------------------------------------------------------
install -d -m 755 "$APP_DIR"
install -m 644 "$SRC_DIR/server.js" "$APP_DIR/server.js"

if [ ! -f "$ENV_FILE" ]; then
  cat > "$ENV_FILE" <<'EOF'
# SEI speed test server settings. After editing: systemctl restart sei-speedtest
HTTP_PORT=80
UDP_PORT=8007
BIND=::
LOG=1
# Client ranges allowed to test (comma-separated CIDRs, IPv4 and/or IPv6). Blank = anyone on the internet.
ALLOW=
EOF
fi
setenv() { if grep -q "^$1=" "$ENV_FILE"; then sed -i "s|^$1=.*|$1=$2|" "$ENV_FILE"; else echo "$1=$2" >> "$ENV_FILE"; fi; }
[ -n "$ALLOW_SET" ] && setenv ALLOW "$ALLOW_VAL"
[ -n "$HTTP_PORT_SET" ] && setenv HTTP_PORT "$HTTP_PORT_SET"
[ -n "$UDP_PORT_SET" ] && setenv UDP_PORT "$UDP_PORT_SET"
chmod 644 "$ENV_FILE"
# shellcheck disable=SC1090
. "$ENV_FILE"
HTTP_PORT=${HTTP_PORT:-80}; UDP_PORT=${UDP_PORT:-8007}

cat > "$UNIT" <<EOF
[Unit]
Description=SEI TR-143 speed/latency test server
After=network-online.target
Wants=network-online.target

[Service]
EnvironmentFile=$ENV_FILE
ExecStart=$(command -v node) $APP_DIR/server.js
DynamicUser=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
Restart=always
RestartSec=2
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

# ---- network tuning for multi-gigabit single-stream tests -------------------------------------------
say "Tuning the network stack"
modprobe tcp_bbr 2>/dev/null || true
{
  echo "# SEI speed test server"
  echo "net.core.rmem_max = 134217728"
  echo "net.core.wmem_max = 134217728"
  echo "net.ipv4.tcp_rmem = 4096 131072 134217728"
  echo "net.ipv4.tcp_wmem = 4096 131072 134217728"
  echo "net.core.somaxconn = 4096"
  echo "net.ipv4.tcp_mtu_probing = 1"
  if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    echo "net.core.default_qdisc = fq"
    echo "net.ipv4.tcp_congestion_control = bbr"
  fi
} > "$SYSCTL"
sysctl -q -p "$SYSCTL" >/dev/null 2>&1 || sysctl -q --system >/dev/null 2>&1 || true

# ---- firewall ---------------------------------------------------------------------------------
if [ "$FIREWALL" = 1 ]; then
  if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
    say "Opening ports in ufw"
    ufw allow OpenSSH >/dev/null 2>&1 || ufw allow 22/tcp >/dev/null
    ufw allow "$HTTP_PORT"/tcp >/dev/null
    [ "$UDP_PORT" != 0 ] && ufw allow "$UDP_PORT"/udp >/dev/null
  elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    say "Opening ports in firewalld"
    firewall-cmd -q --permanent --add-port="$HTTP_PORT"/tcp
    [ "$UDP_PORT" != 0 ] && firewall-cmd -q --permanent --add-port="$UDP_PORT"/udp
    firewall-cmd -q --reload
  fi
fi

# ---- start + self-test --------------------------------------------------------------------------
say "Starting the service"
systemctl daemon-reload
systemctl enable sei-speedtest >/dev/null 2>&1
systemctl restart sei-speedtest
for _ in $(seq 1 20); do curl -fs "http://127.0.0.1:$HTTP_PORT/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -fs "http://127.0.0.1:$HTTP_PORT/health" >/dev/null || { journalctl -u sei-speedtest -n 30 --no-pager; die "service did not start"; }

say "Self-test (local, measures the software not the network)"
mbps() { awk -v b="$1" 'BEGIN { printf "%.0f", b * 8 / 1e6 }'; }
if [ -n "${ALLOW:-}" ]; then
  echo "   skipped: ALLOW is set (127.0.0.1 is only tested when it is in ALLOW)"
else
  DL=$(curl -fs -o /dev/null -w '%{speed_download}' "http://127.0.0.1:$HTTP_PORT/download/1GB.bin")
  UL=$(head -c 500000000 /dev/zero | curl -fs -o /dev/null -w '%{speed_upload}' -T - "http://127.0.0.1:$HTTP_PORT/upload")
  echo "   download $(mbps "$DL") Mbps, upload $(mbps "$UL") Mbps"
fi

PUB4=$(curl -4 -fs --max-time 5 https://api.ipify.org 2>/dev/null || { command -v ip >/dev/null && ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src") print $(i+1)}'; } || true)
PUB6=$(curl -6 -fs --max-time 5 https://api6.ipify.org 2>/dev/null || true)
HOSTPART=${PUB4:-<this server>}; [ "$HTTP_PORT" = 80 ] || HOSTPART="$HOSTPART:$HTTP_PORT"

cat <<EOF

$(say "Installed")
  Status:     systemctl status sei-speedtest      Log: journalctl -u sei-speedtest -f
  Settings:   $ENV_FILE   (restart after editing: systemctl restart sei-speedtest)
  Allowed:    ${ALLOW:-anyone - consider: sudo ./install.sh --allow "<your customer CIDRs>"}
  Public IPs: ${PUB4:-unknown} ${PUB6}

  Put this in ACS Settings -> Speed test servers (one line per test type you want to use it for):
    SEI-IXP | http://$HOSTPART/download/10GB.bin | http://$HOSTPART/upload

  Latency (UDP Echo Plus): ${PUB4:-<this server>} port $UDP_PORT
  Cloud firewall / security group: allow TCP $HTTP_PORT$( [ "$UDP_PORT" != 0 ] && echo " and UDP $UDP_PORT" ) inbound.
EOF

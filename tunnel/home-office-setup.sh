#!/usr/bin/env bash
# Run on the home office test server (Debian/Ubuntu, as root). Connects OUT to the IXP box over WireGuard,
# so nothing has to be opened in the home office firewall. The test server (server.js) then answers the
# traffic the IXP box forwards to it on 10.99.0.2.
#
#   IXP_PUBKEY=<key printed by ixp-box-setup.sh> IXP_ENDPOINT=<IXP box public IP> ./home-office-setup.sh
set -euo pipefail

: "${IXP_PUBKEY:?set IXP_PUBKEY (printed by ixp-box-setup.sh)}"
: "${IXP_ENDPOINT:?set IXP_ENDPOINT to the IXP box public IP or name}"
WG_PORT=${WG_PORT:-51820}
TUNNEL_IXP=10.99.0.1
TUNNEL_HOME=10.99.0.2

apt-get update -qq && apt-get install -y -qq wireguard >/dev/null
umask 077; mkdir -p /etc/wireguard
[ -f /etc/wireguard/home.key ] || wg genkey > /etc/wireguard/home.key
wg pubkey < /etc/wireguard/home.key > /etc/wireguard/home.pub

cat > /etc/wireguard/wg0.conf <<EOF
[Interface]
Address = ${TUNNEL_HOME}/30
PrivateKey = $(cat /etc/wireguard/home.key)
MTU = 1420

[Peer]
# IXP box. Only the tunnel subnet is routed through it - normal traffic from this server is untouched.
PublicKey = ${IXP_PUBKEY}
Endpoint = ${IXP_ENDPOINT}:${WG_PORT}
AllowedIPs = ${TUNNEL_IXP}/32
PersistentKeepalive = 25
EOF

cat > /etc/sysctl.d/90-sei-speedtest.conf <<EOF
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.ipv4.tcp_rmem = 4096 131072 67108864
net.ipv4.tcp_wmem = 4096 131072 67108864
EOF
sysctl -q --system
systemctl enable --now wg-quick@wg0

echo "Home office public key: $(cat /etc/wireguard/home.pub)"
echo "Run ixp-box-setup.sh on the IXP box again with HOME_PUBKEY=$(cat /etc/wireguard/home.pub)"
echo "Then install the test server here (see README) and check: curl -I http://${IXP_ENDPOINT}/download/100MB.bin"

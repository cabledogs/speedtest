#!/usr/bin/env bash
# Run ONCE on the small server in the FCC-designated IXP city (Debian/Ubuntu, as root).
# It becomes the public address of the test server: TCP 80 (speed) and UDP 8007 (latency) arriving here are
# forwarded through a WireGuard tunnel to the test server at the home office, and the replies come back the
# same way. Customers' CPEs are pointed at THIS box's public IP.
#
#   HOME_PUBKEY=<key printed by home-office-setup.sh> ./ixp-box-setup.sh
#
# Run it once without HOME_PUBKEY to get this box's public key, then again with it.
set -euo pipefail

WG_PORT=${WG_PORT:-51820}
TUNNEL_IXP=10.99.0.1     # this box, inside the tunnel
TUNNEL_HOME=10.99.0.2    # home office test server, inside the tunnel
FWD_TCP=${FWD_TCP:-80}
FWD_UDP=${FWD_UDP:-8007}
PUB_IF=${PUB_IF:-$(ip route show default | awk '{print $5; exit}')}

apt-get update -qq && apt-get install -y -qq wireguard nftables >/dev/null
umask 077; mkdir -p /etc/wireguard
[ -f /etc/wireguard/ixp.key ] || wg genkey > /etc/wireguard/ixp.key
wg pubkey < /etc/wireguard/ixp.key > /etc/wireguard/ixp.pub
echo "IXP box public key: $(cat /etc/wireguard/ixp.pub)"
echo "Public interface:   $PUB_IF ($(ip -4 -o addr show "$PUB_IF" | awk '{print $4}' | cut -d/ -f1))"

if [ -z "${HOME_PUBKEY:-}" ]; then
  echo; echo "Now run home-office-setup.sh at the home office with IXP_PUBKEY=$(cat /etc/wireguard/ixp.pub),"
  echo "then run this script again with HOME_PUBKEY=<the key it prints>."
  exit 0
fi

cat > /etc/wireguard/wg0.conf <<EOF
[Interface]
Address = ${TUNNEL_IXP}/30
ListenPort = ${WG_PORT}
PrivateKey = $(cat /etc/wireguard/ixp.key)
MTU = 1420

[Peer]
# home office test server (it connects out to us, so its own address can change / be behind NAT)
PublicKey = ${HOME_PUBKEY}
AllowedIPs = ${TUNNEL_HOME}/32
EOF

# forwarding + NAT: public TCP/UDP -> home server through the tunnel; source rewritten to this box's tunnel
# address so every reply has to come back through the tunnel (and so out through the IXP)
cat > /etc/sysctl.d/90-sei-ixp.conf <<EOF
net.ipv4.ip_forward = 1
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.ipv4.tcp_rmem = 4096 131072 67108864
net.ipv4.tcp_wmem = 4096 131072 67108864
EOF
sysctl -q --system

cat > /etc/nftables.d-sei-ixp.nft <<EOF
table ip sei_ixp {
  chain prerouting {
    type nat hook prerouting priority dstnat;
    iifname "${PUB_IF}" tcp dport ${FWD_TCP} dnat to ${TUNNEL_HOME}
    iifname "${PUB_IF}" udp dport ${FWD_UDP} dnat to ${TUNNEL_HOME}
  }
  chain postrouting {
    type nat hook postrouting priority srcnat;
    oifname "wg0" masquerade
  }
  chain forward {
    type filter hook forward priority mangle;
    # keep TCP segments small enough for the tunnel
    oifname "wg0" tcp flags syn tcp option maxseg size set rt mtu
    iifname "wg0" tcp flags syn tcp option maxseg size set rt mtu
  }
}
EOF
grep -q nftables.d-sei-ixp /etc/nftables.conf || echo 'include "/etc/nftables.d-sei-ixp.nft"' >> /etc/nftables.conf
nft -f /etc/nftables.d-sei-ixp.nft
systemctl enable --now nftables >/dev/null 2>&1 || true
systemctl enable --now wg-quick@wg0
echo; echo "Done. Allow UDP ${WG_PORT} (WireGuard), TCP ${FWD_TCP} and UDP ${FWD_UDP} in this provider's firewall."
echo "Check with: wg show   (a recent 'latest handshake' means the home office is connected)"

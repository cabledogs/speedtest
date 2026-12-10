#!/bin/bash
# Why are downloads (server -> gateway) capped while uploads are fine?
# Run on the speed test server, ideally while a download test is running:  sudo bash diag.sh
IF=$(ip -o route get 8.8.8.8 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p'); IF=${IF:-ens5}

echo "== 1. TCP buffer settings (want 67108864 at the end of tcp_wmem, and wmem_max 67108864)"
sysctl net.ipv4.tcp_wmem net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_congestion_control net.core.default_qdisc
[ -f /etc/sysctl.d/99-tr143.conf ] && echo "   99-tr143.conf: present" || echo "   99-tr143.conf: MISSING - copy it to /etc/sysctl.d/ and run: sudo sysctl -p /etc/sysctl.d/99-tr143.conf"

echo; echo "== 2. Queueing on $IF (want fq; anything else = reboot needed)"
tc qdisc show dev "$IF" | head -5

echo; echo "== 3. Binary and how it is started (want aarch64, and socket-activated=true in the log)"
file /usr/local/bin/tr143-speedtest
sha256sum /usr/local/bin/tr143-speedtest
systemctl is-active tr143-speedtest.socket tr143-speedtest.service
journalctl -u tr143-speedtest --no-pager | grep -m1 -o "socket-activated=[a-z]*"
if strings /usr/local/bin/tr143-speedtest | grep -q "dupFile"; then echo "   OLD build (has the shared-offset bug and 4 MiB send buffer) - install dist/tr143-speedtest-arm64"; else echo "   fixed build"; fi

echo; echo "== 4. Recent downloads as the server saw them"
journalctl -u tr143-speedtest --no-pager | grep "GET /downloads" | tail -5

echo; echo "== 5. AWS throttling counters (want all 0)"
ethtool -S "$IF" | grep allowance_exceeded

echo; echo "== 6. Live downloads right now (run during a test)"
echo "   sndbuf_limited high = server send buffer is the cap (fix 1 or 3)"
echo "   rwnd_limited high   = the gateway's receive window is the cap (not the server)"
echo "   retrans growing     = packet loss on the path"
ss -tin state established '( sport = :80 )' | grep -E "^ESTAB|bytes_acked" | grep -oE "^ESTAB.*|rtt:[^ ]+|cwnd:[0-9]+|send [0-9.]+[MG]bps|delivery_rate [0-9.]+[MG]bps|retrans:[0-9/]+|(busy|rwnd_limited|sndbuf_limited):[^ ]+" | paste -sd' ' | sed 's/ESTAB/\nESTAB/g'
echo

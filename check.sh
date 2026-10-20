#!/usr/bin/env bash
# Tests a SEI speed test server the way a gateway's TR-143 diagnostics use it (e.g. ADTRAN SDG8612):
# time-based multi-connection download, time-based upload (PUT with Content-Length, and chunked POST),
# and UDP Echo Plus latency. Run it from an address that's in the server's ALLOW list.
#
#   ./check.sh <server IP or name> [connections] [seconds]       e.g. ./check.sh 203.0.113.10 4 12
#
# Needs bash, curl and python3. Results measure the path from this machine, not from a gateway.
set -uo pipefail

HOST="${1:?usage: ./check.sh <server> [connections] [seconds]}"
CONNS="${2:-4}"
SECS="${3:-12}"
HTTP_PORT="${HTTP_PORT:-80}"
UDP_PORT="${UDP_PORT:-8007}"
case "$HOST" in *:*:*) URLHOST="[$HOST]" ;; *) URLHOST="$HOST" ;; esac
BASE="http://$URLHOST:$HTTP_PORT"
FAIL=0

ok()   { printf '  \033[32mOK\033[0m    %s\n' "$*"; }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$*"; FAIL=1; }
mbps() { awk -v b="$1" -v s="$2" 'BEGIN { if (s > 0) printf "%.1f", b * 8 / s / 1e6; else print "?" }'; }

echo "SEI server check: $BASE  ($CONNS connections, $SECS s time-based, like TimeBasedTestDuration=$SECS)"

# 1. health
if [ "$(curl -s --max-time 5 "$BASE/health")" = "ok" ]; then ok "health"; else bad "health: no answer from $BASE/health (port $HTTP_PORT blocked, or server not running)"; exit 1; fi

# 2. allowlist: a test URL should not be refused
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -r 0-0 "$BASE/download/1MB.bin")"
case "$code" in
  200|206) ok "this address may test (HTTP $code)" ;;
  403) bad "refused with 403: this machine's IP is not in the server's ALLOW list"; exit 1 ;;
  *) bad "unexpected HTTP $code on a test URL" ;;
esac

# 3. download: N parallel GETs of a file bigger than the test can finish, stopped after SECS (time-based)
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
for i in $(seq 1 "$CONNS"); do
  curl -s -o /dev/null --max-time "$SECS" -w '%{size_download} %{time_total}\n' "$BASE/download/10GB.bin" > "$tmp/dl$i" &
done
wait
read -r bytes secs < <(cat "$tmp"/dl* | awk '{ b += $1; if ($2 > t) t = $2 } END { print b + 0, t + 0 }')
if [ "${bytes%.*}" -gt 0 ]; then ok "download  $(mbps "$bytes" "$secs") Mbps  ($bytes bytes over $CONNS connections, stopped at ${SECS}s)"; else bad "download: no data received"; fi

# 4. upload, PUT with Content-Length (TR-143 style), stopped after SECS
for i in $(seq 1 "$CONNS"); do
  head -c 10000000000 /dev/zero | curl -s -o /dev/null --max-time "$SECS" -T - -H 'Content-Length: 10000000000' \
    -H 'Transfer-Encoding:' -H 'Expect:' -w '%{size_upload} %{time_total}\n' "$BASE/upload" > "$tmp/ul$i" 2>/dev/null &
done
wait
read -r bytes secs < <(cat "$tmp"/ul* | awk '{ b += $1; if ($2 > t) t = $2 } END { print b + 0, t + 0 }')
if [ "${bytes%.*}" -gt 0 ]; then ok "upload    $(mbps "$bytes" "$secs") Mbps  (PUT with Content-Length, $CONNS connections)"; else bad "upload (PUT): nothing sent"; fi

# 5. upload, fixed size: the server must answer only after the last byte (fails if it answers early)
size=20000000
resp="$(head -c "$size" /dev/zero | curl -s --max-time 60 -X POST -H 'Transfer-Encoding: chunked' --data-binary @- "$BASE/upload")"
if [ "$resp" = "received $size bytes" ]; then ok "upload    chunked POST of $size bytes fully received before the reply"; else bad "upload (chunked POST): server said '${resp:-nothing}'"; fi

# 6. UDP Echo Plus (TR-143 UDPEchoDiagnostics)
python3 - "$HOST" "$UDP_PORT" <<'EOF' || FAIL=1
import socket, struct, sys, time
host, port = sys.argv[1], int(sys.argv[2])
fam = socket.getaddrinfo(host, port, 0, socket.SOCK_DGRAM)[0]
s = socket.socket(fam[0], socket.SOCK_DGRAM); s.settimeout(1.0)
rtts, resp_sns = [], []
for sn in range(1, 21):
    pkt = struct.pack("!IIIII", sn, 0, 0, 0, 0) + b"\0" * 44
    t0 = time.perf_counter(); s.sendto(pkt, fam[4])
    try:
        data, _ = s.recvfrom(2048)
    except socket.timeout:
        continue
    rtts.append((time.perf_counter() - t0) * 1000)
    gen, resp_sn, recv_ts, reply_ts, fails = struct.unpack("!IIIII", data[:20])
    if gen == sn: resp_sns.append(resp_sn)
    time.sleep(0.05)
if not rtts:
    print(f"  \033[31mFAIL\033[0m  UDP Echo Plus: no replies on UDP {port} (port blocked in the cloud firewall?)"); sys.exit(1)
rtts.sort()
plus = len(resp_sns) > 1 and all(b > a for a, b in zip(resp_sns, resp_sns[1:]))
print(f"  \033[32mOK\033[0m    UDP Echo Plus  {len(rtts)}/20 replies, median {rtts[len(rtts)//2]:.1f} ms, min {rtts[0]:.1f} ms"
      + ("" if plus else "  (replies are plain echo, not Echo Plus)"))
EOF

echo
[ "$FAIL" = 0 ] && echo "All checks passed." || { echo "Some checks failed."; exit 1; }

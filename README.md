# SEI speed test server

The far end for the TR-143 speed tests the ACS runs on customer gateways: Manual, CAF and Next Level.
It is also ready for UDP latency tests. One Node.js file, no dependencies, installed with one command on
a cloud server.

| What | URL to put in ACS Settings |
|---|---|
| Download | `http://<server>/download/10GB.bin` (any size: `500MB.bin`, `2GB.bin`, `10GB.bin` …) |
| Upload | `http://<server>/upload` (POST or PUT, any length) |
| Health check | `http://<server>/health` |
| Latency (UDP Echo Plus) | UDP port 8007 |

## Install on a cloud server

You need Ubuntu 22.04+ or Debian 12+, ideally in an FCC-designated IXP city, with an unmetered port.

```bash
git clone https://github.com/cabledogs/speedtest
cd speedtest
sudo ./install.sh --allow "203.0.113.0/22, 198.51.100.0/24, 2001:db8::/32"
```

Replace the `--allow` ranges with **your customer IP ranges** (the public addresses your gateways use).
Without `--allow`, anyone on the internet can use your box's bandwidth.

The installer:
1. **Node.js:** installs it if needed (18 or newer).
2. **Program:** copies it to `/opt/sei-speedtest`.
3. **Service:** creates the `sei-speedtest` system service. It starts at boot, restarts if it stops, and runs with no special privileges.
4. **Settings:** writes `/etc/sei-speedtest.env`.
5. **Network tuning:** BBR congestion control and large TCP buffers, so one connection can reach multi-gigabit speeds.
6. **Firewall:** opens TCP 80 and UDP 8007 in `ufw` or `firewalld` if one is active.
7. **Check:** runs a self-test, then prints the exact line to paste into **ACS Settings → Speed test servers**:
   ```
   SEI-IXP | http://<server IP>/download/10GB.bin | http://<server IP>/upload
   ```

**Also open TCP 80 and UDP 8007 inbound in the cloud provider's firewall / security group.**

To check it from a PC on your network:
```bash
curl -o /dev/null -w '%{speed_download}\n' http://<server IP>/download/1GB.bin    # bytes/second
head -c 200000000 /dev/zero | curl -s -T - http://<server IP>/upload               # "received 200000000 bytes"
```

## Day to day

| | |
|---|---|
| Status | `systemctl status sei-speedtest` |
| Live log (one line per test: client, bytes, time, Mbps) | `journalctl -u sei-speedtest -f` |
| Change settings | edit `/etc/sei-speedtest.env`, then `systemctl restart sei-speedtest` |
| Change allowed ranges | `sudo ./install.sh --allow "<CIDRs>"` |
| Update | `git pull && sudo ./install.sh` (your settings are kept) |
| Remove | `sudo ./install.sh --uninstall` |

### Settings (`/etc/sei-speedtest.env`)

| Variable | Default | |
|---|---|---|
| `ALLOW` | blank (anyone) | Comma-separated CIDRs that may test, IPv4 and/or IPv6. `/health` is always open. |
| `HTTP_PORT` | 80 | |
| `UDP_PORT` | 8007 | UDP Echo Plus for latency tests; 0 turns it off |
| `BIND` | `::` | All IPv4 and IPv6 addresses. Falls back to IPv4 only on servers without IPv6. |
| `LOG` | 1 | 0 = no per-test log lines |

## Notes

* **Uploads:** an upload is answered only after every byte has arrived. A plain web server that replies straight away makes gateways report "413 bytes in 0.3 ms".
* **Download data:** random, so nothing on the path can compress it and inflate results.
* **Time-based tests:** a gateway stopping mid-download is normal (e.g. `TimeBasedTestDuration = 12` on the SDG8612). Use a download file big enough to outlast the test: `10GB.bin` covers 2 Gb plans for 12 s+.
* **Port speed:** the server's network port is the limit. The software does about 30 Gbps down and 7–10 Gbps up locally. Testing 2 Gb plans at full speed needs more than a 1 Gbps port.
* **Hand-run option:** on non-Debian systems run it directly: `HTTP_PORT=80 ALLOW="…" node server.js` (Node 18+).

## Run it on Amazon Lightsail

[`lightsail/`](lightsail/) creates this server on AWS in one command, at a fixed monthly price with data
included (from $5–7 a month for 50 CAF subscribers on 100 Mbps tiers). It's in us-east-1 (Ashburn, Washington DC metro),
with a static IP and the ports opened: `ALLOW="…" ./deploy.sh`. See [lightsail/README.md](lightsail/README.md).

## Check a server

`./check.sh <server>` tests a server the way a gateway's TR-143 diagnostics use it, e.g. the SDG8612.
It runs a time-based download over several connections, a time-based PUT upload, a fixed-size chunked POST
(which must be fully received before the reply), and UDP Echo Plus. Run it from an address in `ALLOW`.

## CloudFront option

[`cloudfront/`](cloudfront/) runs the same TR-143 download and upload tests on Amazon CloudFront instead of
your own server, plus a browser test page. Gateways test against their nearest CloudFront edge.
It deploys with one script, `ALLOW="…" ./deploy.sh`. Limits compared with this server: fixed download sizes, uploads must be
**HTTP PUT with Content-Length** (max 5 GB), and there's no UDP Echo Plus. See [cloudfront/README.md](cloudfront/README.md).

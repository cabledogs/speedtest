# SEI TR-143 test server

The far end for the speed tests the ACS runs on CPEs (Manual, CAF, Next Level), and for UDP latency tests later.
It is one Node.js file with no dependencies.

| What | URL to put in ACS Settings |
|---|---|
| Download | `http://<server>/download/10GB.bin` (any size: `500MB.bin`, `2GB.bin`, `10GB.bin` …) |
| Upload | `http://<server>/upload` (POST or PUT, any length) |
| Health check | `http://<server>/health` |
| Latency (UDP Echo Plus) | UDP port 8007 |

* **Upload answering:** an upload is answered only after every byte has arrived. A server that replies straight away gives "413 bytes in 0.3 ms" results.
* **Download data:** random data, so nothing on the path can compress it.
* **Time-based tests:** a CPE stopping mid-download is normal (e.g. `TimeBasedTestDuration = 12`). For those, use a download file big enough to outlast the test, e.g. `10GB.bin` for 2 Gb plans.
* **Log:** each test writes one line (client, bytes, ms, Mbps) to the journal: `journalctl -u sei-speedtest -f`.
* **Capacity:** on loopback it moves about 30 Gbps down and 9 Gbps up, so the network port is the limit, not the software.

## Install (either location)

```bash
apt-get install -y nodejs            # Node 18 or newer
mkdir -p /opt/sei-speedtest && cp server.js /opt/sei-speedtest/
cp sei-speedtest.service /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now sei-speedtest
curl -o /dev/null -w '%{speed_download}\n' http://localhost/download/1GB.bin
```

## Option A (recommended): run it on a server in the IXP city

Rent a server in the FCC-designated IXP metro nearest your customers, with an unmetered port at least as fast as
your fastest plan, and install the test server on it as above. Then point the CAF and Next Level server lists at it.

## Option B: keep the server at the home office, route the traffic out through the IXP and back

```
CPE ──► SEI network ──► internet ──► IXP box (public IP) ══WireGuard══► home office test server
CPE ◄── SEI network ◄── internet ◄── IXP box             ◄═════════════ (replies return the same way)
```

You still need the small IXP-city box, but it only forwards traffic. CPEs are pointed at the **IXP box's** public IP.

1. On the IXP box, run `tunnel/ixp-box-setup.sh`. It installs WireGuard and prints its public key.
2. At the home office, run `IXP_PUBKEY=<that key> IXP_ENDPOINT=<IXP box IP> tunnel/home-office-setup.sh`. It prints the home key.
3. On the IXP box, run `HOME_PUBKEY=<home key> tunnel/ixp-box-setup.sh`.
4. Install the test server at the home office (above).
5. In the IXP provider's firewall, open UDP 51820 (WireGuard), TCP 80 and UDP 8007.

The home office connects out, so nothing needs opening there. TCP 80 and UDP 8007 arriving at the IXP box are
forwarded through the tunnel. The source is rewritten to the box's tunnel address, so replies are forced back
through the tunnel and out of the IXP city.

**Things to know about option B:**
* **Uplink load:** every test crosses your internet uplink twice, out to the IXP box and back to the office. A 2 Gb download test is 2 Gb outbound and 2 Gb inbound at the same time.
* **Throughput ceiling:** the IXP box's port and CPU (WireGuard encryption) cap the throughput. Size it for your fastest plan.
* **Measured path:** latency covers customer → IXP → home office. That's longer, so stricter than customer → IXP.
* **Compliance:** USAC describes the test server as "located at" an FCC-designated IXP. Confirm with your compliance contact that a forwarded setup is acceptable before relying on it for CAF reporting. Option A doesn't have that question.
* **Client IPs:** the home server's log shows the tunnel address, not customer IPs. The IXP box's own logs, or the ACS, show which CPE tested.

## Environment settings

| Variable | Default | |
|---|---|---|
| `HTTP_PORT` | 80 | |
| `UDP_PORT` | 8007 | 0 turns UDP echo off |
| `BIND` | 0.0.0.0 | |
| `LOG` | 1 | 0 = no per-test log lines |

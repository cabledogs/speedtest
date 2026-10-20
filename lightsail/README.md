# SEI server on Amazon Lightsail

The cheapest way to run the SEI TR-143 server on AWS. Lightsail is a fixed monthly price with data transfer
included, unlike CloudFront or EC2, which bill per GB. `deploy.sh` creates the server, gives it a static IP,
opens the ports, installs the server from this repo, and prints the line for the ACS.

It works with the ADTRAN SDG8612 and other gateways that run TR-143 diagnostics: plain HTTP downloads (time-based is fine),
uploads by PUT or POST with or without `Content-Length`, several connections per test, and UDP Echo Plus for latency.

## Deploy

You need the AWS CLI v2 with credentials that can use Lightsail, plus `curl`.

```bash
cd lightsail
ALLOW="203.0.113.0/22, 198.51.100.0/24, 2001:db8::/32" ./deploy.sh
```

Replace the `ALLOW` ranges with **your customer IP ranges** (the public addresses your gateways use).
It takes about 5 minutes and ends with:

```
  Put this in ACS Settings -> Speed test servers:
    SEI-IXP | http://<static IP>/download/10GB.bin | http://<static IP>/upload

  Latency (UDP Echo Plus): <static IP> port 8007
```

Then check it from an allowed address, the way a gateway uses it:

```bash
../check.sh <static IP>          # 4 connections, 12 s time-based, like the SDG8612
```

Settings (environment): `ALLOW`, `NAME` (`sei-speedtest`), `AWS_REGION` (`us-east-1`), `SIZE` (`micro`), `BRANCH` (`main`).

**Location:** `us-east-1` is N. Virginia (Ashburn), in the Washington DC metro. That's the only US Lightsail
region in an FCC-designated IXP city: Ohio and Oregon are not. Confirm Washington DC against the FCC's current list for your filings.

## Size and cost

Both download and upload count toward Lightsail's data allowance. Above it, outbound data costs about $0.09/GB.

| `SIZE` | Price/month | RAM | Data included |
|---|---|---|---|
| nano | $5 | 0.5 GB | 1 TB |
| **micro** (default) | $7 | 1 GB | 2 TB |
| small | $12 | 2 GB | 3 TB |
| medium | $24 | 4 GB | 4 TB |
| large | $44 | 8 GB | 5 TB |

Prices are for Linux with a public IPv4 address. Confirm current prices on the Lightsail pricing page.

CAF data for **50 subscribers**: about 42 download and 42 upload tests each per test week, 15 seconds each.
The test week falls in one month, so that month carries all of it:

| CAF tier | Data per test week | Fits in |
|---|---|---|
| 25/3 | ~110 GB | nano |
| 100/20 | ~470 GB | nano or micro |
| 1000/500 | ~5.9 TB | large, plus ~1 TB overage (~$90), or point gigabit tiers elsewhere |

**50 gateways at once:** the software handled 50 simultaneous 100 Mbps tests (5.4 Gbps total) in testing.
Lightsail doesn't publish its network speed, so check yours: run `check.sh` with more connections from a
well-connected machine (`../check.sh <IP> 16 12`). If the total falls short of what your tiers need at once,
have the ACS spread the tests across the hour instead of starting all 50 together.
CAF only requires one test per hour.

## SDG8612 / ACS settings

| Setting | Value |
|---|---|
| Download URL | `http://<static IP>/download/10GB.bin`. The file is generated as it's sent, so only the bytes the test pulls count. |
| Upload URL | `http://<static IP>/upload` |
| `TimeBasedTestDuration` | 10–15 s (CAF tests are 10–15 seconds; the SDG8612 commonly uses 12) |
| `NumberOfConnections` | Whatever your ACS profile uses. The server takes any number. |
| `TestFileLength` (upload) | Large enough to outlast the time-based test, e.g. 1 GB for 500 Mbps up |
| UDP Echo | Host `<static IP>`, port 8007 |

## Day to day

* **Logs:** in the Lightsail console, open the instance and choose **Connect using SSH**. Then run `journalctl -u sei-speedtest -f`
  to see one line per test, including refused addresses.
* **Change ALLOW:** over SSH, run `sudo /opt/sei-speedtest-src/install.sh --allow "<new ranges>"`.
* **Update the server:** `cd /opt/sei-speedtest-src && sudo git pull && sudo ./install.sh`
* **If the install fails:** read `sudo cat /var/log/sei-speedtest-install.log`.
* **Data used this month:** Lightsail console → instance → **Metrics** → Network out.
* **Remove everything:** `./teardown.sh`. This deletes the instance and releases the IP, so the ACS URLs stop working.

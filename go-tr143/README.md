# TR-143 speed test server (Go)

A single static binary that serves TR-143 HTTP download and upload tests, built for the RDOF / CAF tests the
ACS runs on single-connection gateways such as the SDG8612. Runs on Amazon Linux (x86 or ARM).

| What | URL to put in ACS Settings |
|---|---|
| Download, timed | `http://<server>/downloads/12s.bin`: streams for 12 seconds (1–60), then closes. Stops early at `-timed-max` bytes (default 2000000000, for the WR6895) |
| Download, timed with its own limit | `http://<server>/downloads/12s-3300000000.bin`: 12 seconds or that many bytes, whichever first. In the ACS: `.../downloads/12s-{size}.bin` |
| Download, by size | `http://<server>/downloads/2500MB.bin` (any size: `125MB.bin`, `1GB.bin`, `2500MB.bin` …) |
| Download, stream | `http://<server>/downloads/stream` (size set by `-stream-size`) |
| Download, your own files | `http://<server>/downloads/<file>` (files in `/var/www/tr143/downloads`; a real file wins over a size name) |
| Upload | `http://<server>/uploads/<name>` (PUT or POST). Answers 200 when the body is complete, when the gateway closes its side early, or 2 s after it stops sending (timed uploads; `-upload-idle`) |
| Health check | `http://<server>/healthz` |

Size names are served from the in-memory test data, so there are no files on disk to create. KB/MB/GB are powers
of 1000, KiB/MiB/GiB powers of 1024, a bare number is bytes, and the largest allowed is `-max-file` (default 20GB).
Some gateways (e.g. the Comtrend WR6895) want a file name in the URL, so use the size form for all of them. Keep
each test under 4 GiB: TR-143 byte counters are 32-bit, and a 4 GiB test overflows them.

**Timed downloads** send no `Content-Length`: the gateway reads until the server closes the connection, and that
close is the end of the file. The 12 seconds are measured at the server; the gateway's own timing (BOM/EOM) is what
gives its result, so the speed is right even if the stream ends on the byte limit first. The log line says which
ended it: `ended by time` or `ended by byte limit`.

## Files

| File | What it is |
|---|---|
| `dist/tr143-speedtest-amd64` | Ready-to-run binary for x86 instances (c7i, c6in, c5n) |
| `dist/tr143-speedtest-arm64` | Ready-to-run binary for ARM / Graviton instances (c6gn, c7gn) |
| `dist/tr143-speedtest-freebsd-amd64` | Ready-to-run binary for FreeBSD on x86 |
| `dist/tr143-speedtest-freebsd-arm64` | Ready-to-run binary for FreeBSD on ARM |
| `freebsd/tr143_speedtest`, `freebsd/sysctl-tr143.conf` | FreeBSD startup script (rc.d) and TCP tuning |
| `main.go`, `signal_unix.go`, `go.mod` | Source |
| `tr143-speedtest.service`, `tr143-speedtest.socket` | systemd units (socket-activated on port 80) |
| `99-tr143.conf` | TCP tuning for 2 Gbit single-connection tests (goes in `/etc/sysctl.d/`) |
| `diag.sh` | Troubleshooting: run during a test if downloads are slow |
| `schedule.csv` | Reference: 50 gateways, one test slot each per hour |

## Install

Check which binary the instance needs with `uname -m`: `x86_64` uses `-amd64`, `aarch64` uses `-arm64`.

```bash
sudo install -m 755 dist/tr143-speedtest-$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/') /usr/local/bin/tr143-speedtest
sudo cp tr143-speedtest.service tr143-speedtest.socket /etc/systemd/system/
sudo cp 99-tr143.conf /etc/sysctl.d/ && sudo sysctl -p /etc/sysctl.d/99-tr143.conf
sudo systemctl daemon-reload && sudo systemctl enable --now tr143-speedtest.socket
sudo reboot   # once, so the fq setting reaches the network card
```

After the reboot, warm it up (builds the test file in memory) and check it:

```bash
curl http://localhost/healthz
```

The test file lives in `/dev/shm`, which is half the instance's RAM. Set `-stream-size` in the service file so it
fits: `2500mb` (about 10 s at 2 Gbit) needs an 8 GB instance.

## Install on FreeBSD

FreeBSD has no systemd and no `/dev/shm`, so it uses an rc.d script, and the test data goes in `/tmp`. Run as root:

```sh
install -m 755 dist/tr143-speedtest-freebsd-$(uname -m | sed 's/aarch64/arm64/') /usr/local/bin/tr143-speedtest
install -m 555 freebsd/tr143_speedtest /usr/local/etc/rc.d/
cat freebsd/sysctl-tr143.conf >> /etc/sysctl.conf && service sysctl restart
sysrc tr143_speedtest_enable=YES
service tr143_speedtest start
fetch -o /dev/null http://localhost/healthz && tail /var/log/tr143-speedtest.log
```

- **Settings:** change the server's options with `sysrc tr143_speedtest_args="-listen :80 -stream-size 2500mb -idle-exit 0"`, then `service tr143_speedtest restart`. Use `_args`, not `_flags`: FreeBSD hands `_flags` to daemon(8) itself, which fails with "unrecognized syslog facility". Keep `-idle-exit 0`: there is no socket activation to start it again.
- **Keeping the test data in RAM:** `/tmp` is on disk unless it's a tmpfs. Either way it stays in the file cache once read, if the machine has a few GB of RAM free. To force RAM, add `tmpfs /tmp tmpfs rw,mode=1777 0 0` to `/etc/fstab` and reboot.
- **Log:** `/var/log/tr143-speedtest.log` (each test's bytes, time, Mbit/s and how it ended).
- **Restarts:** daemon(8) restarts the server if it stops.

## Build from source

```bash
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -o dist/tr143-speedtest-amd64 .
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -o dist/tr143-speedtest-arm64 .
CGO_ENABLED=0 GOOS=freebsd GOARCH=amd64 go build -trimpath -o dist/tr143-speedtest-freebsd-amd64 .
CGO_ENABLED=0 GOOS=freebsd GOARCH=arm64 go build -trimpath -o dist/tr143-speedtest-freebsd-arm64 .
```

## Troubleshooting

- **No download result when tests overlap:** fixed here; older builds shared one file offset between downloads.
- **Downloads stop near 1 Gbit while uploads reach 2 Gbit:** run `sudo bash diag.sh` during a download test.
  Usually `99-tr143.conf` isn't loaded or an old build is installed.
- **Upload Error_Timeout after ~12 s:** fixed here. A timed upload announces a large length and stops early;
  older builds waited for the rest. The log now says `stopped early` for these.
- **A test was cut short:** `journalctl -u tr143-speedtest | grep SHORT`
- **AWS throttled the instance:** `ethtool -S ens5 | grep allowance_exceeded` (all should be 0)

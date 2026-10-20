# CloudFront speed test

A speed test on Amazon CloudFront. It serves two kinds of client:

* **Gateways (TR-143):** download and upload URLs over plain HTTP that the ACS can put in a gateway's
  `DownloadDiagnostics` / `UploadDiagnostics`, the same way as the SEI server in the repo root.
  The far end is the gateway's nearest CloudFront edge, so you don't run a server.
* **People (browser):** a test page at the distribution's root that measures latency, jitter, download and upload.

| What | URL |
|---|---|
| TR-143 download | `http://<distribution>.cloudfront.net/download/10GB.bin` (also `500MB.bin`, `2GB.bin`) |
| TR-143 upload | `http://<distribution>.cloudfront.net/upload` (**HTTP PUT** with `Content-Length`, up to 5 GB) |
| Browser test | `https://<distribution>.cloudfront.net/` |

## How it differs from the SEI server

| | SEI server (repo root) | CloudFront |
|---|---|---|
| Download sizes | Any size, generated on the fly | Only the sizes in `DOWNLOAD_SIZES` (default 500MB, 2GB, 10GB; max 50 GB) |
| Upload | POST or PUT, any length, chunked OK | **PUT only**, must send `Content-Length`, max 5 GB per test |
| Latency (UDP Echo Plus) | UDP 8007 | **Not possible.** CloudFront is HTTP only. Use the SEI server, or the TCP open times in the download results. |
| Allowlist | `--allow` | `ALLOW=` (AWS WAF) |
| Where the test ends | Your server's port | The gateway's nearest CloudFront edge (upload: the S3 region) |

* **Download:** the files are random data in a private S3 bucket, cached at each edge.
  The **first test of each file at a new edge is a cache miss**: CloudFront pulls the file from S3 while
  it serves it, so that test can read low. Later tests at that edge come from the cache. If a result
  looks low, run it again.
* **Upload:** a PUT goes through CloudFront into S3. S3 answers only after the last byte arrives, as the SEI
  server does. The data lands in the bucket under `upload` and is deleted after a day.
  Gateways that upload with POST, or with chunked encoding (no `Content-Length`), won't work. Point those at the SEI server.
* **Time-based tests:** fine. A gateway that stops mid-download or mid-upload just drops the connection.

## Deploy

You need the AWS CLI v2 with credentials that can create CloudFormation, S3, CloudFront and WAF resources, plus `curl`.

```bash
cd cloudfront
ALLOW="203.0.113.0/22, 198.51.100.0/24, 2001:db8::/32" ./deploy.sh
```

Replace the `ALLOW` ranges with **your customer IP ranges**, as with `install.sh --allow`. Without `ALLOW`,
anyone who finds the URL can download 10 GB files from your account. `ALLOW` needs the stack in `us-east-1`, which is the default.
Note that `ALLOW` also limits who can open the browser page.

The script:
1. **Stack:** creates or updates the CloudFormation stack (about 5 minutes the first time).
2. **Files:** streams random data into S3 for each download size. Nothing is written to disk, but the
   bytes go up from your machine, so 10 GB takes a while on a slow link. Run it from an EC2 instance in
   the same region to go faster. Files already in the bucket are skipped on later runs.
3. **Check:** without `ALLOW`, does a 1 MB download and a 10 MB PUT over plain HTTP and prints the status codes.
4. **ACS line:** prints the line to paste into **ACS Settings → Speed test servers**:
   ```
   SEI-CloudFront | http://dxxxxxxxx.cloudfront.net/download/10GB.bin | http://dxxxxxxxx.cloudfront.net/upload
   ```

Settings (environment): `STACK_NAME` (`cf-speedtest`), `AWS_REGION` (`us-east-1`), `ALLOW`, `DOWNLOAD_SIZES` (`"500MB 2GB 10GB"`).

To change the allowlist or sizes, run `./deploy.sh` again with new values.

## Check it by hand

From an allowed address:

```bash
curl -o /dev/null -w '%{http_code} %{speed_download}\n' http://<distribution>.cloudfront.net/download/500MB.bin
head -c 200000000 /dev/urandom > /tmp/up.bin
curl -o /dev/null -w '%{http_code}\n' -T /tmp/up.bin http://<distribution>.cloudfront.net/upload   # 200
```

Use `-T <file>`, not `-T -`. From stdin, curl sends chunked encoding, and S3 rejects that with `411`.
`curl -sI http://<distribution>.cloudfront.net/download/500MB.bin | grep -i x-cache` shows `Hit` or `Miss from cloudfront`.

## Tear down

```bash
./teardown.sh
```

## Cost

* **Data transfer out:** you pay CloudFront rates for every byte gateways download. A 12-second test
  on a 2 Gb plan is about 3 GB. CloudFront's free tier covers 1 TB a month; after that, US rates start around $0.085/GB.
* **Uploads:** inbound data to CloudFront is billed at about $0.02/GB. S3 storage for a day of upload data is negligible.
* **Allowlist:** AWS WAF is about $5 a month per web ACL, plus $1 per rule and $0.60 per million requests.

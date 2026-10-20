# CloudFront Speed Test

A browser speed test served from Amazon CloudFront. It measures:

| Metric | How | What it reflects |
|---|---|---|
| Latency / jitter | 20 sequential GETs of a 4-byte cached file | Round trip to your nearest **edge** |
| Download | 6 parallel streams pulling a 25 MB cached file for 10 s | Throughput from the **edge cache** |
| Upload | 6 parallel streams POSTing 2 MB chunks for 10 s | Throughput through CloudFront to the **origin region** (Lambda sink) |

The page also shows which edge served you (`x-amz-cf-pop`) and whether the file came from the edge cache (`x-cache`).

## Architecture

```
browser ──► CloudFront ──► S3 (private, OAC)          index.html, ping.txt, 25MB.bin
                  └──────► Lambda function URL         /upload  (discards the body, returns 200)
```

Each request adds a random `?r=` query string to bypass the browser cache. CloudFront's
*CachingOptimized* policy leaves query strings out of the cache key, so these requests
still hit the edge cache.

## Deploy

You need the AWS CLI v2 with credentials that can create CloudFormation, S3, CloudFront, Lambda and IAM resources.

```bash
cd cloudfront
./deploy.sh                                   # stack "cf-speedtest" in us-east-1
STACK_NAME=my-test AWS_REGION=eu-west-1 ./deploy.sh
```

The first deploy takes about 5 minutes, mostly for CloudFront. The script prints the URL at the end.
Run the test twice: the first run at a new edge is usually a cache **Miss**, which measures the
pull from S3 rather than the edge.

To redeploy after you edit `site/index.html`, run `./deploy.sh` again.

## Tear down

```bash
./teardown.sh
```

## Cost and abuse notes

- Downloads are billed as CloudFront data transfer out. One test moves roughly 0.5–2 GB on a fast connection.
- The upload Lambda URL is public (`AuthType: NONE`), and so is `/upload` on the distribution.
  Anyone who has the URL can make it invoke. If that's a concern, add `ReservedConcurrentExecutions`
  to `UploadFunction` to cap it, or put AWS WAF rate limiting on the distribution.
- Upload speed includes the edge-to-region hop, so it is lower than download for users far from the stack's region.

# loadtest — HTTP load generator for the ALB autoscaling lab

Sends browser-like HTTP requests to the Application Load Balancer and reports
latency, status codes, errors, and per-instance distribution, so you can
observe the Auto Scaling Group reacting to load. Scales across multiple CPU
cores with `--workers`.

## Install

```powershell
pip install -r tools/loadtest/requirements.txt
# optional, only for --http2:
pip install "httpx[http2]"
```

## Get the ALB URL

```powershell
terraform output -raw alb_url
```

## Usage

```
python tools/loadtest/loadtest.py <url> [options]
```

Key options (run `python tools/loadtest/loadtest.py -h` for the full list):

| Option | Meaning |
|---|---|
| `-n N` / `-d SEC` | total requests, or run duration |
| `-r RPS` | constant rate, requests per second; `-r 0` = max speed, no pacing |
| `--stages "d:r,d:r,..."` | stepped ramp profile instead of a constant rate |
| `-c N` | max concurrent requests **per worker** |
| `--workers N` | parallel event loops, one per CPU core (default 1) |
| `--http2` | multiplex connections for higher client throughput |
| `--no-keep-alive` | fresh connection per request (raises target CPU per request) |
| `--jitter 0..1` | randomize intervals so traffic is not perfectly uniform |
| `--max-rate N` | safety cap on requests per second |
| `--interval SEC` | live status line interval |
| `--output file.csv` | dump raw per-request data for charting |
| `--watch-asg NAME` | show ASG desired/InService/average CPU (needs boto3 + AWS creds) |

## Examples

```powershell
# 5000 requests at a steady 50 rps
python tools/loadtest/loadtest.py http://<alb-dns>/ -n 5000 -r 50

# Max speed: 8 event loops, 2000 concurrent each, 200k requests total
python tools/loadtest/loadtest.py http://<alb-dns>/ -n 200000 -r 0 --workers 8 -c 2000

# Heavy single-core run with a fresh connection per request (more target CPU)
python tools/loadtest/loadtest.py http://<alb-dns>/ -n 200000 -r 0 -c 2000 --no-keep-alive

# 5 minutes at 100 rps with jitter, watching the ASG
python tools/loadtest/loadtest.py http://<alb-dns>/ -d 600 -r 100 --jitter 0.2 --watch-asg alb-web-web-asg
```

## Why is the CPU barely moving?

The instances run Nginx serving a tiny static page over plain HTTP — that is
very cheap, so even thousands of requests per second translate to only a few
percent of CPU on a `t3.micro`. To actually move the average CPU:

1. **Send more requests** — use `-r 0` (max speed) plus `--workers` equal to
   your CPU core count and a high `-c` (2000+). The reported `actual rps` is
   the real throughput; if it is far below what you asked, raise `-c`.
2. **Make each request cost more** — `--no-keep-alive` forces a new TCP
   handshake per request, which is significantly more CPU on the target.
3. **Hold the load** — EC2 CPU metrics update every 5 minutes, so a short burst
   barely registers. Run for several minutes.
4. **Watch the errors** — many `timeout`/`connection` errors mean the client is
   saturating itself (or the target is rejecting traffic), not loading the app.

Also remember `t3.micro` has roughly a 10% CPU baseline per vCPU; sustained
load above it can consume burst credits and cost money if the instance runs in
unlimited mode.

## Notes

- **AWS credentials** for `--watch-asg` come from the standard environment
  (`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` / `AWS_REGION`) or an AWS
  profile. The tool never reads `secrets.auto.tfvars`.
- **Autoscaling reaction is slow**: EC2 CPU metrics update every 5 minutes by
  default, so the first scale-out may appear only after 5-10 minutes, and
  scale-in is slower still.
- A single machine is limited by its own CPU and network. For hundreds of
  thousands of rps you need several machines running this tool in parallel.

#!/usr/bin/env python3
"""HTTP load generator for the HMP621 ALB autoscaling lab.

Sends browser-like HTTP requests to the ALB and reports latency, status codes,
errors, and per-instance distribution. Scales across multiple CPU cores with
`--workers`, and can run in a no-pacing "saturate" mode with `-r 0`.

Examples:
    # 5000 requests at a steady 50 rps
    python loadtest.py http://<alb-dns>/ -n 5000 -r 50

    # Maximum speed from 8 event loops (each loop ~1 core), 2000 conns each
    python loadtest.py http://<alb-dns>/ -n 200000 -r 0 --workers 8 -c 2000

    # 5 minutes at 100 rps with jitter, watching the ASG
    python loadtest.py http://<alb-dns>/ -d 600 -r 100 --jitter 0.2 \
        --watch-asg alb-web-web-asg
"""

from __future__ import annotations

import argparse
import asyncio
import csv
import random
import re
import sys
import threading
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone

import httpx

INSTANCE_ID_RE = re.compile(r"Instance ID:\s*(i-[0-9a-fA-F]+)")

BROWSER_HEADERS = {
    "User-Agent": (
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    ),
    "Accept": (
        "text/html,application/xhtml+xml,application/xml;q=0.9,"
        "image/avif,image/webp,image/apng,*/*;q=0.8"
    ),
    "Accept-Language": "en-US,en;q=0.9",
    "Cache-Control": "no-cache",
    "Upgrade-Insecure-Requests": "1",
}


def percentile(sorted_values: list[float], p: float) -> float | None:
    """Return the p-th percentile (0..100) of a sorted list, or None if empty."""
    if not sorted_values:
        return None
    k = (len(sorted_values) - 1) * (p / 100.0)
    lo = int(k)
    hi = min(lo + 1, len(sorted_values) - 1)
    return sorted_values[lo] + (sorted_values[hi] - sorted_values[lo]) * (k - lo)


class Stats:
    """Thread-safe accumulator shared by all worker loops."""

    def __init__(self, collect_rows: bool) -> None:
        self._lock = threading.Lock()
        self.sent = 0
        self.done = 0
        self.errors = 0
        self.latencies: list[float] = []
        self.statuses: Counter[int] = Counter()
        self.instances: Counter[str] = Counter()
        self.error_types: Counter[str] = Counter()
        self.collect_rows = collect_rows
        self.rows: list[tuple[float, float, int, str]] = []

    def inc_sent(self) -> None:
        with self._lock:
            self.sent += 1

    def record(
        self,
        latency_ms: float,
        status: int | None,
        instance_id: str,
        err_type: str | None,
    ) -> None:
        with self._lock:
            self.done += 1
            self.latencies.append(latency_ms)
            if status is not None:
                self.statuses[status] += 1
            if instance_id:
                self.instances[instance_id] += 1
            if err_type:
                self.errors += 1
                self.error_types[err_type] += 1
            if self.collect_rows:
                self.rows.append((time.time(), latency_ms, status or 0, instance_id))

    def snapshot(self) -> dict:
        with self._lock:
            return {
                "sent": self.sent,
                "done": self.done,
                "errors": self.errors,
                "statuses": dict(self.statuses),
                "instances": dict(self.instances),
                "error_types": dict(self.error_types),
                "lat": sorted(self.latencies),
            }


async def fire_request(
    client: httpx.AsyncClient,
    url: str,
    timeout: float,
    sem: asyncio.Semaphore,
    stats: Stats,
) -> None:
    began = time.perf_counter()
    status: int | None = None
    instance_id = ""
    err_type: str | None = None
    try:
        resp = await client.get(url, timeout=timeout)
        status = resp.status_code
        match = INSTANCE_ID_RE.search(resp.text)
        if match:
            instance_id = match.group(1)
        if status >= 500:
            err_type = "http_5xx"
        elif status >= 400:
            err_type = "http_4xx"
    except httpx.TimeoutException:
        err_type = "timeout"
    except httpx.TransportError:
        err_type = "connection"
    finally:
        sem.release()

    latency_ms = (time.perf_counter() - began) * 1000.0
    stats.record(latency_ms, status, instance_id, err_type)


async def run_stage(
    client: httpx.AsyncClient,
    url: str,
    timeout: float,
    sem: asyncio.Semaphore,
    stats: Stats,
    count: int,
    t0: float,
    jitter: float,
    rps: float | None,
) -> None:
    """Dispatch ``count`` requests; ``rps=None`` means no pacing (max speed)."""
    pending: set[asyncio.Task] = set()
    interval = 1.0 / rps if rps else 0.0
    for i in range(count):
        if rps:
            due = t0 + i * interval
            if jitter:
                due += random.uniform(-jitter, jitter) * interval
            wait = due - time.perf_counter()
            if wait > 0:
                await asyncio.sleep(wait)
        await sem.acquire()
        stats.inc_sent()
        task = asyncio.create_task(fire_request(client, url, timeout, sem, stats))
        pending.add(task)
        task.add_done_callback(pending.discard)
    if pending:
        await asyncio.gather(*pending, return_exceptions=True)


def build_client(args: argparse.Namespace) -> httpx.AsyncClient:
    headers = dict(BROWSER_HEADERS)
    headers["Connection"] = "keep-alive" if args.keep_alive else "close"
    limits = httpx.Limits(
        max_connections=args.concurrency,
        max_keepalive_connections=args.concurrency if args.keep_alive else 0,
    )
    kwargs = dict(
        headers=headers,
        follow_redirects=True,
        limits=limits,
        trust_env=False,
    )
    if args.http2:
        try:
            client = httpx.AsyncClient(**kwargs, http2=True)
            return client
        except ImportError:
            print(
                "warning: HTTP/2 needs the h2 package; "
                "run 'pip install \"httpx[http2]\"'. Falling back to HTTP/1.1.",
                file=sys.stderr,
            )
    return httpx.AsyncClient(**kwargs)


async def run_load(
    args: argparse.Namespace,
    stages: list[tuple[float, float]] | None,
    count: int,
    rate: float | None,
    stats: Stats,
) -> None:
    sem = asyncio.Semaphore(args.concurrency)
    async with build_client(args) as client:
        if stages:
            t0 = time.perf_counter()
            for dur, rps in stages:
                c = int(dur * rps)
                await run_stage(
                    client, args.url, args.timeout, sem, stats, c, t0, args.jitter,
                    rps if rps else None,
                )
                t0 = time.perf_counter()
        else:
            await run_stage(
                client, args.url, args.timeout, sem, stats, count,
                time.perf_counter(), args.jitter, rate,
            )


def _run_worker(
    args: argparse.Namespace,
    stages: list[tuple[float, float]] | None,
    count: int,
    rate: float | None,
    stats: Stats,
) -> None:
    asyncio.run(run_load(args, stages, count, rate, stats))


class ASGWatcher:
    """Reads Auto Scaling Group state and average CPU via boto3 (synchronous)."""

    def __init__(self, name: str, region: str) -> None:
        self.name = name
        self.region = region
        self._asg = None
        self._cw = None
        self._disabled = False
        self._warned = False

    def _ensure(self) -> bool:
        if self._disabled:
            return False
        try:
            import boto3
        except ImportError:
            if not self._warned:
                print(
                    "warning: boto3 is not installed; run 'pip install boto3' "
                    "to use --watch-asg",
                    file=sys.stderr,
                )
                self._warned = True
            self._disabled = True
            return False
        if self._asg is None:
            self._asg = boto3.client("autoscaling", region_name=self.region)
            self._cw = boto3.client("cloudwatch", region_name=self.region)
        return True

    def snapshot(self) -> str:
        if not self._ensure():
            return ""
        try:
            groups = self._asg.describe_auto_scaling_groups(
                AutoScalingGroupNames=[self.name]
            )
            group = groups["AutoScalingGroups"][0]
            desired = group["DesiredCapacity"]
            inservice = sum(
                1
                for inst in group["Instances"]
                if inst["LifecycleState"] == "InService"
            )
            return f"ASG desired={desired} InService={inservice} CPU={self._latest_cpu()}%"
        except Exception as exc:  # noqa: BLE001 - report once and disable
            if not self._warned:
                print(
                    f"warning: ASG watch failed ({exc}); continuing without ASG info",
                    file=sys.stderr,
                )
                self._warned = True
            self._disabled = True
            return ""

    def _latest_cpu(self):
        end = datetime.now(timezone.utc)
        start = end - timedelta(minutes=15)
        resp = self._cw.get_metric_statistics(
            Namespace="AWS/EC2",
            MetricName="CPUUtilization",
            Dimensions=[{"Name": "AutoScalingGroupName", "Value": self.name}],
            StartTime=start,
            EndTime=end,
            Period=300,
            Statistics=["Average"],
        )
        points = sorted(resp["Datapoints"], key=lambda d: d["Timestamp"])
        if points:
            return round(points[-1]["Average"], 1)
        return "n/a"


def print_status(stats: Stats, elapsed: float, asg_watcher: ASGWatcher | None) -> None:
    snap = stats.snapshot()
    rps = snap["done"] / elapsed if elapsed else 0.0
    line = (
        f"[{elapsed:7.1f}s] sent={snap['sent']} done={snap['done']} "
        f"rps={rps:7.1f} err={snap['errors']}"
    )
    if snap["lat"]:
        line += (
            f"  p50={percentile(snap['lat'], 50):.0f}ms "
            f"p95={percentile(snap['lat'], 95):.0f}ms"
        )
    if asg_watcher:
        info = asg_watcher.snapshot()
        if info:
            line += "  |  " + info
    print(line, flush=True)


def print_summary(stats: Stats, elapsed: float, url: str, output: str | None) -> None:
    snap = stats.snapshot()
    lat = snap["lat"]
    print()
    print("=" * 62)
    print("Load test summary")
    print(f"  target         : {url}")
    print(f"  elapsed        : {elapsed:.1f}s")
    print(f"  sent / complete: {snap['sent']} / {snap['done']}")
    rps = snap["done"] / elapsed if elapsed else 0.0
    print(f"  actual rps     : {rps:.1f}")
    print(f"  errors         : {snap['errors']}")
    if snap["error_types"]:
        print(f"  error types    : {snap['error_types']}")
    if lat:
        print(
            "  latency (ms)   : "
            f"p50={percentile(lat, 50):.0f} p90={percentile(lat, 90):.0f} "
            f"p95={percentile(lat, 95):.0f} p99={percentile(lat, 99):.0f} "
            f"max={lat[-1]:.0f}"
        )
    print(f"  status codes   : {snap['statuses']}")
    if snap["instances"]:
        total = snap["done"] or 1
        print("  instance spread:")
        for iid, count in sorted(
            snap["instances"].items(), key=lambda kv: kv[1], reverse=True
        ):
            print(f"    {iid}  {count} ({100 * count / total:.1f}%)")
    if output:
        write_csv(output, stats)
        print(f"  raw data       : {output}")
    print("=" * 62)


def write_csv(path: str, stats: Stats) -> None:
    snap = stats.snapshot()
    with open(path, "w", newline="", encoding="utf-8") as handle:
        writer = csv.writer(handle)
        writer.writerow(["timestamp", "latency_ms", "status", "instance_id"])
        for row in stats.rows:
            writer.writerow(row)


def parse_stages(text: str) -> list[tuple[float, float]]:
    stages: list[tuple[float, float]] = []
    for part in text.split(","):
        part = part.strip()
        if not part:
            continue
        try:
            dur_s, rps_s = part.split(":", 1)
            dur, rps = float(dur_s), float(rps_s)
        except ValueError:
            raise SystemExit(f"invalid stage '{part}' (expected 'duration:rps')")
        if dur <= 0 or rps < 0:
            raise SystemExit(
                f"invalid stage '{part}': duration must be > 0 and rps >= 0"
            )
        stages.append((dur, rps))
    if not stages:
        raise SystemExit("--stages requires at least one 'duration:rps'")
    return stages


def clamp_rate(rps: float, max_rate: float, label: str) -> float:
    if rps > max_rate:
        print(
            f"warning: {label} {rps:g} exceeds --max-rate {max_rate:g}; "
            f"clamping to {max_rate:g}",
            file=sys.stderr,
        )
        return float(max_rate)
    return rps


def split_counts(total: int, workers: int) -> list[int]:
    base, rem = divmod(total, workers)
    counts = [base] * workers
    for i in range(rem):
        counts[i] += 1
    return counts


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Send browser-like HTTP requests to the ALB and report statistics."
    )
    parser.add_argument("url", help="ALB URL to load, e.g. http://<alb-dns>/")

    count = parser.add_mutually_exclusive_group()
    count.add_argument("-n", "--requests", type=int, help="total number of requests")
    count.add_argument("-d", "--duration", type=float, help="run duration in seconds")

    parser.add_argument(
        "-r", "--rate", type=float, default=10.0,
        help="requests per second; use 0 for maximum speed, no pacing (default: 10)",
    )
    parser.add_argument(
        "--stages",
        help='ramp profile of "duration:rps,duration:rps", e.g. "120:20,300:150,300:20"',
    )
    parser.add_argument(
        "-c", "--concurrency", type=int, default=500,
        help="maximum concurrent requests per worker (default: 500)",
    )
    parser.add_argument(
        "--workers", type=int, default=1,
        help="parallel event loops (one per CPU core, default: 1)",
    )
    parser.add_argument(
        "--http2", action="store_true",
        help="use HTTP/2 for higher per-connection throughput (needs httpx[http2])",
    )
    parser.add_argument(
        "--jitter", type=float, default=0.0,
        help="random interval jitter as a fraction of the spacing, 0..1 (default: 0)",
    )
    parser.add_argument(
        "--timeout", type=float, default=10.0,
        help="per-request timeout in seconds (default: 10)",
    )
    keep = parser.add_mutually_exclusive_group()
    keep.add_argument(
        "--keep-alive", dest="keep_alive", action="store_true",
        help="reuse TCP connections (default)",
    )
    keep.add_argument(
        "--no-keep-alive", dest="keep_alive", action="store_false",
        help="open a new connection per request (more target CPU per request)",
    )
    parser.set_defaults(keep_alive=True)

    parser.add_argument(
        "--max-rate", type=float, default=1000000.0,
        help="safety cap on requests per second (default: 1000000)",
    )
    parser.add_argument(
        "--interval", type=float, default=5.0,
        help="live status interval in seconds (default: 5)",
    )
    parser.add_argument(
        "--output", help="CSV file to write raw per-request data",
    )
    parser.add_argument(
        "--watch-asg", help="Auto Scaling Group name to monitor (via boto3)",
    )
    parser.add_argument(
        "--region", default="eu-north-1",
        help="AWS region for --watch-asg (default: eu-north-1)",
    )
    return parser


def main() -> None:
    args = build_parser().parse_args()

    if args.stages and (args.requests is not None or args.duration is not None):
        raise SystemExit(
            "--stages cannot be combined with -n/--requests or -d/--duration"
        )
    if args.concurrency < 1 or args.workers < 1:
        raise SystemExit("--concurrency and --workers must be >= 1")
    if args.interval <= 0 or args.timeout <= 0:
        raise SystemExit("--interval and --timeout must be > 0")
    if not 0 <= args.jitter <= 1:
        raise SystemExit("--jitter must be between 0 and 1")

    stages = parse_stages(args.stages) if args.stages else None

    if stages:
        stages = [
            (dur, clamp_rate(rps, args.max_rate, f"stage {i + 1} rate"))
            for i, (dur, rps) in enumerate(stages)
        ]
        total = int(sum(dur * rps for dur, rps in stages))
        per_worker_stages = [(dur, rps / args.workers) for dur, rps in stages]
        per_worker_counts = [0] * args.workers
    else:
        args.rate = clamp_rate(args.rate, args.max_rate, "rate")
        if args.requests is not None:
            total = args.requests
            if args.rate == 0:
                per_worker_rate = None
            else:
                per_worker_rate = args.rate / args.workers
        elif args.duration is not None:
            if args.rate == 0:
                raise SystemExit(
                    "rate 0 (max speed) needs -n/--requests; -d/--duration "
                    "cannot express an unbounded run"
                )
            total = int(args.duration * args.rate)
            per_worker_rate = args.rate / args.workers
        else:
            raise SystemExit("specify -n/--requests, -d/--duration, or --stages")
        per_worker_stages = None
        per_worker_counts = split_counts(total, args.workers)

    if total <= 0:
        raise SystemExit("nothing to do: computed total request count is 0")

    stats = Stats(collect_rows=args.output is not None)
    asg_watcher = ASGWatcher(args.watch_asg, args.region) if args.watch_asg else None

    print(
        f"workers={args.workers} concurrency/worker={args.concurrency} "
        f"total_requests={total}"
    )

    started = time.monotonic()
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        if stages:
            futures = [
                pool.submit(
                    _run_worker, args, per_worker_stages, 0, None, stats
                )
                for _ in range(args.workers)
            ]
        else:
            futures = [
                pool.submit(
                    _run_worker, args, None, per_worker_counts[i], per_worker_rate, stats
                )
                for i in range(args.workers)
            ]

        while not all(f.done() for f in futures):
            time.sleep(args.interval)
            print_status(stats, time.monotonic() - started, asg_watcher)

        for fut in futures:
            fut.result()  # surface any worker exception

    elapsed = time.monotonic() - started
    print_summary(stats, elapsed, args.url, args.output)


if __name__ == "__main__":
    main()

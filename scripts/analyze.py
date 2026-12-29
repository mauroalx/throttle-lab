#!/usr/bin/env python3
"""Analyze throttle-lab campaign results.

Reads vegeta binary output and kernel metric CSVs from results/.
Produces:
- Per-scenario summary statistics
- 1-second window percentile timeseries
- Throttling vs latency correlation analysis
"""

import json
import os
import struct
import sys
from pathlib import Path
from collections import defaultdict
import csv

RESULTS_DIR = Path(os.environ.get("RESULTS_DIR", "results"))


def read_vegeta_bin(path):
    """Read vegeta binary format.

    Each record: timestamp(uint64 ns) status(uint16) latency(uint64 ns)
    body_size(uint64) ... (see vegeta source)

    We read the full binary format: 48 bytes per record.
    Fields: timestamp(8) status_code(2) latency(8) bytes_out(8)
            bytes_in(8) body(8) error(2+N) attack(2+N) seq(8) code(2)

    Simplified: we parse just what we need.
    """
    records = []
    with open(path, "rb") as f:
        data = f.read()

    offset = 0
    while offset < len(data):
        if offset + 24 > len(data):
            break
        ts_ns = struct.unpack(">Q", data[offset : offset + 8])[0]
        status = struct.unpack(">H", data[offset + 8 : offset + 10])[0]
        latency_ns = struct.unpack(">Q", data[offset + 10 : offset + 18])[0]
        bytes_out = struct.unpack(">Q", data[offset + 18 : offset + 26])[0]
        bytes_in = struct.unpack(">Q", data[offset + 26 : offset + 34])[0]
        body_len = struct.unpack(">Q", data[offset + 34 : offset + 42])[0]
        offset += 42 + body_len

        # error string length
        if offset + 2 > len(data):
            break
        err_len = struct.unpack(">H", data[offset : offset + 2])[0]
        offset += 2 + err_len

        # attack string length
        if offset + 2 > len(data):
            break
        atk_len = struct.unpack(">H", data[offset : offset + 2])[0]
        offset += 2 + atk_len

        # seq (uint64) + code (uint16)
        if offset + 10 > len(data):
            break
        offset += 10

        records.append({
            "ts_ns": ts_ns,
            "status": status,
            "latency_ns": latency_ns,
            "latency_ms": latency_ns / 1_000_000,
        })

    return records


def read_vegeta_json(path):
    """Read vegeta JSON output (one JSON object per line)."""
    records = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
                records.append({
                    "ts_ns": rec["timestamp"],
                    "status": rec["status_code"],
                    "latency_ns": rec["latency"],
                    "latency_ms": rec["latency"] / 1_000_000,
                })
            except (json.JSONDecodeError, KeyError):
                continue
    return records


def read_metrics_csv(path):
    """Read kernel metrics CSV from collect-metrics.sh."""
    rows = []
    with open(path) as f:
        reader = csv.DictReader(f)
        for row in reader:
            rows.append({
                "ts_mono": float(row["ts_mono"]),
                "nr_periods": int(row["nr_periods"]),
                "nr_throttled": int(row["nr_throttled"]),
                "throttled_usec": int(row["throttled_usec"]),
            })
    return rows


def percentile(sorted_vals, p):
    """Compute p-th percentile from sorted values."""
    if not sorted_vals:
        return 0
    k = (len(sorted_vals) - 1) * p / 100
    f = int(k)
    c = f + 1
    if c >= len(sorted_vals):
        return sorted_vals[-1]
    d = k - f
    return sorted_vals[f] + d * (sorted_vals[c] - sorted_vals[f])


def compute_windowed_stats(records, window_sec=1.0):
    """Compute latency percentiles in time windows.

    CTO adjustment #4: Use 1s windows for percentiles,
    document sample count per window.
    """
    if not records:
        return []

    min_ts = records[0]["ts_ns"]
    windows = []
    current_window = []
    window_start = min_ts

    for rec in records:
        while rec["ts_ns"] >= window_start + window_sec * 1e9:
            if current_window:
                lats = sorted(r["latency_ms"] for r in current_window)
                ok = sum(1 for r in current_window if r["status"] == 200)
                err = len(current_window) - ok
                windows.append({
                    "window_start_ns": window_start,
                    "window_sec": (window_start - min_ts) / 1e9,
                    "count": len(current_window),
                    "ok": ok,
                    "errors": err,
                    "p50_ms": percentile(lats, 50),
                    "p95_ms": percentile(lats, 95),
                    "p99_ms": percentile(lats, 99),
                    "max_ms": lats[-1],
                })
            current_window = []
            window_start += int(window_sec * 1e9)
        current_window.append(rec)

    if current_window:
        lats = sorted(r["latency_ms"] for r in current_window)
        ok = sum(1 for r in current_window if r["status"] == 200)
        windows.append({
            "window_start_ns": window_start,
            "window_sec": (window_start - min_ts) / 1e9,
            "count": len(current_window),
            "ok": ok,
            "errors": len(current_window) - ok,
            "p50_ms": percentile(lats, 50),
            "p95_ms": percentile(lats, 95),
            "p99_ms": percentile(lats, 99),
            "max_ms": lats[-1],
        })

    return windows


def analyze_scenario(name, results_dir):
    """Analyze a single scenario."""
    vegeta_file = results_dir / f"{name}_vegeta.json"
    metrics_file = results_dir / f"{name}_metrics.csv"

    if not vegeta_file.exists():
        print(f"  SKIP {name}: no vegeta data")
        return None

    records = read_vegeta_json(vegeta_file)
    if not records:
        print(f"  SKIP {name}: empty vegeta data")
        return None

    lats = sorted(r["latency_ms"] for r in records)
    ok = sum(1 for r in records if r["status"] == 200)
    timeouts = sum(1 for r in records if r["status"] == 0)
    errors = len(records) - ok

    summary = {
        "name": name,
        "total_requests": len(records),
        "ok": ok,
        "errors": errors,
        "timeouts": timeouts,
        "p50_ms": percentile(lats, 50),
        "p95_ms": percentile(lats, 95),
        "p99_ms": percentile(lats, 99),
        "max_ms": lats[-1] if lats else 0,
    }

    # Windowed analysis (1s windows)
    windows = compute_windowed_stats(records, window_sec=1.0)
    summary["windows_1s"] = windows

    # Also compute 250ms windows for comparison
    windows_250ms = compute_windowed_stats(records, window_sec=0.25)
    summary["windows_250ms"] = windows_250ms

    # Kernel metrics
    if metrics_file.exists():
        metrics = read_metrics_csv(metrics_file)
        if metrics and len(metrics) > 1:
            total_throttled = metrics[-1]["nr_throttled"] - metrics[0]["nr_throttled"]
            total_periods = metrics[-1]["nr_periods"] - metrics[0]["nr_periods"]
            total_throttled_us = metrics[-1]["throttled_usec"] - metrics[0]["throttled_usec"]
            summary["throttling"] = {
                "total_periods": total_periods,
                "total_throttled": total_throttled,
                "throttled_pct_periods": (
                    total_throttled / total_periods * 100
                    if total_periods > 0
                    else 0
                ),
                "total_throttled_usec": total_throttled_us,
                "throttled_pct_time": (
                    total_throttled_us
                    / (
                        (metrics[-1]["ts_mono"] - metrics[0]["ts_mono"])
                        * 1_000_000
                    )
                    * 100
                    if metrics[-1]["ts_mono"] > metrics[0]["ts_mono"]
                    else 0
                ),
            }
            summary["kernel_metrics"] = metrics

    return summary


def main():
    results_dir = RESULTS_DIR
    if len(sys.argv) > 1:
        results_dir = Path(sys.argv[1])

    print(f"Analyzing results in {results_dir}")

    # Find all scenarios
    scenarios = set()
    for f in results_dir.glob("*_vegeta.json"):
        name = f.stem.replace("_vegeta", "")
        scenarios.add(name)

    if not scenarios:
        print("No scenario data found.")
        return

    all_results = {}
    for name in sorted(scenarios):
        print(f"\nAnalyzing {name}...")
        result = analyze_scenario(name, results_dir)
        if result:
            all_results[name] = result
            print(f"  Requests: {result['total_requests']}")
            print(f"  OK: {result['ok']}, Errors: {result['errors']}, Timeouts: {result['timeouts']}")
            print(f"  p50={result['p50_ms']:.2f}ms  p95={result['p95_ms']:.2f}ms  p99={result['p99_ms']:.2f}ms  max={result['max_ms']:.2f}ms")
            if "throttling" in result:
                t = result["throttling"]
                print(f"  Throttled: {t['total_throttled']}/{t['total_periods']} periods ({t['throttled_pct_periods']:.1f}%)")
                print(f"  Throttled time: {t['total_throttled_usec']}us ({t['throttled_pct_time']:.1f}% of wall time)")

    # Save combined results
    output_file = results_dir / "analysis.json"
    serializable = {}
    for k, v in all_results.items():
        s = {key: val for key, val in v.items() if key != "kernel_metrics"}
        serializable[k] = s

    with open(output_file, "w") as f:
        json.dump(serializable, f, indent=2)
    print(f"\nResults saved to {output_file}")


if __name__ == "__main__":
    main()

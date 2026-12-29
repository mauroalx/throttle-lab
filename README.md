# throttle-lab

Companion repository for the article **"Your Container Is Running Out of CPU While Your Server Is Idle"**.

A controlled experiment correlating Linux CFS bandwidth throttling with client-visible latency degradation.

## What this repository contains

- `src/main.rs` — Rust + Axum HTTP service with deterministic CPU-bound workload
- `scripts/` — Campaign orchestration, cgroup setup, kernel metric collection, analysis
- `results/` — Raw experimental data (Vegeta JSON, kernel metric CSVs, environment info)

## Environment

| Component | Value |
|-----------|-------|
| Platform | KVM virtual machine, 32 vCPUs |
| Kernel | 6.12.107+deb13-amd64 |
| cgroup | v2, cpu controller, service runs directly under cgroup (no container runtime) |
| Load generator | Vegeta v12.12.0 (open-loop) |
| Service | Rust + Axum, single-threaded tokio runtime |

## Building

```bash
cargo build --release
```

## Running the service

```bash
PORT=8080 ./target/release/throttle-lab
# GET /work?n=5000000  — deterministic CPU workload
# GET /health          — health check
```

## Reproducing the experiment

```bash
# 1. Install vegeta
go install github.com/tsenart/vegeta@latest

# 2. Run the full campaign
bash scripts/campaign.sh
```

## Protocol amendments

The experimental protocol was reviewed and amended before data collection. Key amendments:

1. Hardware described as KVM VM (not bare-metal)
2. Assembly verification of compute loop (black_box on both operands)
3. 1-second windows for latency percentiles (250ms for kernel metrics)
4. Burst experiment includes control (burst without CPU limit)
5. Live transition experiment added (quota change under load)
6. Ancestor cgroup cpu.max verified (no limits)

## Data integrity notes

- Rep 1 kernel metrics for scenarios A, B, C, D, F are empty (0 bytes) due to a race condition in the initial metric collection script. Vegeta data from these runs remains valid.
- All steady-state scenarios (A, B, C, D, F) have 3 repetitions. Burst (E) and transition experiments have 1 run each.
- An earlier transition run (v1) restarted the load generator between phases (~8.85s gap). The continuous transition (v2, reported in the article) kept the load generator running throughout.

## License

Apache-2.0

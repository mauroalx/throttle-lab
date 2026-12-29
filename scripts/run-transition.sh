#!/usr/bin/env bash
set -euo pipefail

QUOTA_BEFORE="${1:?Usage: run-transition.sh <quota_before> <quota_after> <rate> <total_duration> <switch_at>}"
QUOTA_AFTER="${2:?quota_after required}"
RATE="${3:?rate required}"
TOTAL_DURATION="${4:?total_duration required (e.g., 120s)}"
SWITCH_AT="${5:?switch_at required (seconds from start, e.g., 60)}"

SCENARIO="transition-${QUOTA_BEFORE}-to-${QUOTA_AFTER}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
RESULTS_DIR="$PROJECT_DIR/results/$SCENARIO"
BINARY="$PROJECT_DIR/target/release/throttle-lab"
CGROUP_PATH="/sys/fs/cgroup/throttle-lab"
PORT=9090
PERIOD=100000
SERVICE_CPU=4
VEGETA_CPU=6
COOLDOWN=10

mkdir -p "$RESULTS_DIR"

echo "=== Transition Experiment: $SCENARIO ==="
echo "  quota: $QUOTA_BEFORE -> $QUOTA_AFTER at t=${SWITCH_AT}s"
echo "  rate=$RATE  duration=$TOTAL_DURATION"
date -Iseconds > "$RESULTS_DIR/start_time.txt"

cleanup() {
    kill "$SERVICE_PID" 2>/dev/null || true
    kill "$METRICS_PID" 2>/dev/null || true
    wait "$SERVICE_PID" 2>/dev/null || true
    wait "$METRICS_PID" 2>/dev/null || true
}
trap cleanup EXIT

bash "$SCRIPT_DIR/setup-cgroup.sh" create
bash "$SCRIPT_DIR/setup-cgroup.sh" set "$QUOTA_BEFORE" "$PERIOD"

echo "--- Starting service on CPU $SERVICE_CPU ---"
taskset -c "$SERVICE_CPU" "$BINARY" &
SERVICE_PID=$!
sleep 1

bash "$SCRIPT_DIR/setup-cgroup.sh" add "$SERVICE_PID"
curl -s "http://127.0.0.1:$PORT/health" > "$RESULTS_DIR/health.json"

echo "--- Starting metric collector (250ms) ---"
bash "$SCRIPT_DIR/collect-metrics.sh" "$CGROUP_PATH" "$RESULTS_DIR/kernel-metrics.csv" 250 &
METRICS_PID=$!

echo "--- Cooldown ${COOLDOWN}s ---"
sleep "$COOLDOWN"

echo "--- Starting vegeta attack in background ---"
VEGETA_START_NS=$(date +%s%N)
echo "$VEGETA_START_NS" > "$RESULTS_DIR/vegeta_start_ns.txt"

echo "GET http://127.0.0.1:$PORT/work?n=100000" | \
    taskset -c "$VEGETA_CPU" vegeta attack \
        -rate="$RATE" -duration="$TOTAL_DURATION" \
        -timeout=10s -workers=10 \
        2>"$RESULTS_DIR/vegeta-stderr.txt" | \
    tee "$RESULTS_DIR/vegeta-raw.bin" | \
    vegeta encode --to json > "$RESULTS_DIR/vegeta-results.json" &
VEGETA_PID=$!

echo "--- Waiting ${SWITCH_AT}s before quota change ---"
sleep "$SWITCH_AT"

SWITCH_NS=$(date +%s%N)
echo "$SWITCH_NS" > "$RESULTS_DIR/switch_time_ns.txt"
echo "--- SWITCHING quota: $QUOTA_BEFORE -> $QUOTA_AFTER ---"
echo "  wall time: $(date -Iseconds)"
echo "  mono ns: $SWITCH_NS"

bash "$SCRIPT_DIR/setup-cgroup.sh" set "$QUOTA_AFTER" "$PERIOD"
cat "$CGROUP_PATH/cpu.max" > "$RESULTS_DIR/cpu_max_after.txt"

echo "--- Waiting for vegeta to finish ---"
wait "$VEGETA_PID" || true

echo "--- Generating reports ---"
vegeta report < "$RESULTS_DIR/vegeta-raw.bin" > "$RESULTS_DIR/vegeta-report.txt" 2>&1
vegeta report -type=hist[0,1ms,5ms,10ms,25ms,50ms,100ms,250ms,500ms,1s,5s] \
    < "$RESULTS_DIR/vegeta-raw.bin" > "$RESULTS_DIR/vegeta-histogram.txt" 2>&1

kill "$METRICS_PID" 2>/dev/null || true
wait "$METRICS_PID" 2>/dev/null || true

kill "$SERVICE_PID" 2>/dev/null || true
wait "$SERVICE_PID" 2>/dev/null || true

cat "$CGROUP_PATH/cpu.stat" > "$RESULTS_DIR/cpu-stat-final.txt"
date -Iseconds > "$RESULTS_DIR/end_time.txt"

echo "=== Transition experiment complete ==="
echo "  Switch at: $SWITCH_NS"
echo "  Results in $RESULTS_DIR/"

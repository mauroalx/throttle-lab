#!/usr/bin/env bash
set -euo pipefail

SCENARIO="${1:?Usage: run-scenario.sh <scenario-name> <quota> <rate> <duration> [burst_opts]}"
QUOTA="${2:?quota required (e.g., 50000 or 'max')}"
RATE="${3:?rate required (requests/sec)}"
DURATION="${4:?duration required (e.g., 60s)}"
BURST_OPTS="${5:-}"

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

echo "=== Scenario: $SCENARIO ==="
echo "  quota=$QUOTA  rate=$RATE  duration=$DURATION"
echo "  service_cpu=$SERVICE_CPU  vegeta_cpu=$VEGETA_CPU"
echo "  cgroup=$CGROUP_PATH"
date -Iseconds > "$RESULTS_DIR/start_time.txt"

cleanup() {
    kill "$SERVICE_PID" 2>/dev/null || true
    kill "$METRICS_PID" 2>/dev/null || true
    wait "$SERVICE_PID" 2>/dev/null || true
    wait "$METRICS_PID" 2>/dev/null || true
}
trap cleanup EXIT

echo "--- Checking ancestor cgroups ---"
bash "$SCRIPT_DIR/setup-cgroup.sh" create 2>&1 | tee "$RESULTS_DIR/cgroup-ancestors.txt"

if [ "$QUOTA" = "max" ]; then
    bash "$SCRIPT_DIR/setup-cgroup.sh" unlimited
else
    bash "$SCRIPT_DIR/setup-cgroup.sh" set "$QUOTA" "$PERIOD"
fi

echo "--- Recording cpu.max ---"
cat "$CGROUP_PATH/cpu.max" > "$RESULTS_DIR/cpu_max.txt"

echo "--- Starting service on CPU $SERVICE_CPU ---"
taskset -c "$SERVICE_CPU" "$BINARY" &
SERVICE_PID=$!
sleep 1

if ! kill -0 "$SERVICE_PID" 2>/dev/null; then
    echo "ERROR: service failed to start" >&2
    exit 1
fi

bash "$SCRIPT_DIR/setup-cgroup.sh" add "$SERVICE_PID"

echo "--- Verifying service health ---"
curl -s "http://127.0.0.1:$PORT/health" | tee "$RESULTS_DIR/health.json"
echo ""

echo "--- Recording system state ---"
{
    echo "=== uname ==="
    uname -a
    echo "=== cpu.max ==="
    cat "$CGROUP_PATH/cpu.max"
    echo "=== cpu.stat (pre) ==="
    cat "$CGROUP_PATH/cpu.stat"
    echo "=== mpstat (1s) ==="
    mpstat -P "$SERVICE_CPU,$VEGETA_CPU" 1 1 2>/dev/null || echo "mpstat not available"
    echo "=== date ==="
    date -Iseconds
} > "$RESULTS_DIR/system-state.txt" 2>&1

echo "--- Starting metric collector (250ms) ---"
bash "$SCRIPT_DIR/collect-metrics.sh" "$CGROUP_PATH" "$RESULTS_DIR/kernel-metrics.csv" 250 &
METRICS_PID=$!

echo "--- Cooldown ${COOLDOWN}s ---"
sleep "$COOLDOWN"

echo "--- Running vegeta attack: rate=$RATE duration=$DURATION ---"
VEGETA_START_NS=$(date +%s%N)
echo "$VEGETA_START_NS" > "$RESULTS_DIR/vegeta_start_ns.txt"

if [ -n "$BURST_OPTS" ]; then
    echo "GET http://127.0.0.1:$PORT/work?n=100000" | \
        taskset -c "$VEGETA_CPU" vegeta attack \
            -rate="$RATE" -duration="$DURATION" \
            -timeout=10s -workers=10 \
            $BURST_OPTS \
            2>"$RESULTS_DIR/vegeta-stderr.txt" | \
        tee "$RESULTS_DIR/vegeta-raw.bin" | \
        vegeta encode --to json > "$RESULTS_DIR/vegeta-results.json"
else
    echo "GET http://127.0.0.1:$PORT/work?n=100000" | \
        taskset -c "$VEGETA_CPU" vegeta attack \
            -rate="$RATE" -duration="$DURATION" \
            -timeout=10s -workers=10 \
            2>"$RESULTS_DIR/vegeta-stderr.txt" | \
        tee "$RESULTS_DIR/vegeta-raw.bin" | \
        vegeta encode --to json > "$RESULTS_DIR/vegeta-results.json"
fi

echo "--- Generating vegeta report ---"
vegeta report < "$RESULTS_DIR/vegeta-raw.bin" > "$RESULTS_DIR/vegeta-report.txt" 2>&1
vegeta report -type=hist[0,1ms,5ms,10ms,25ms,50ms,100ms,250ms,500ms,1s,5s] \
    < "$RESULTS_DIR/vegeta-raw.bin" > "$RESULTS_DIR/vegeta-histogram.txt" 2>&1

echo "--- Recording final cpu.stat ---"
cat "$CGROUP_PATH/cpu.stat" > "$RESULTS_DIR/cpu-stat-final.txt"

echo "--- Stopping metric collector ---"
kill "$METRICS_PID" 2>/dev/null || true
wait "$METRICS_PID" 2>/dev/null || true

echo "--- Stopping service ---"
kill "$SERVICE_PID" 2>/dev/null || true
wait "$SERVICE_PID" 2>/dev/null || true

date -Iseconds > "$RESULTS_DIR/end_time.txt"

echo "=== Scenario $SCENARIO complete ==="
echo "  Results in $RESULTS_DIR/"
ls -la "$RESULTS_DIR/"

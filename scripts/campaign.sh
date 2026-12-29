#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
RESULTS_DIR="$PROJECT_DIR/results"
BINARY="$PROJECT_DIR/throttle-lab"
export PATH="$HOME/bin:$PATH"

# --- Campaign parameters ---
SERVICE_PORT=19091
SERVICE_CPU=4
LOAD_CPU=6
WORK_N=5000000
CGROUP_NAME="throttle-lab"
CGROUP_PATH="/sys/fs/cgroup/$CGROUP_NAME"

# Durations
WARMUP_SEC=5
MEASURE_SEC=30
COOLDOWN_SEC=10
REPS=3

# --- Derived after characterization ---
RATE=""           # requests/sec, set by characterize()
QUOTA_A="max"     # no limit
QUOTA_B=""        # sufficient
QUOTA_C=""        # near-limit
QUOTA_D=""        # insufficient
QUOTA_F=""        # corrected (same as B)

timestamp() { date +%Y%m%d_%H%M%S; }

log() { echo "[$(date +%H:%M:%S)] $*"; }

# --- Phase 0: Characterize ---
characterize() {
    log "=== PHASE 0: Characterization ==="

    # Start service without cgroup limits
    PORT=$SERVICE_PORT taskset -c $SERVICE_CPU "$BINARY" &
    local svc_pid=$!
    sleep 2

    # Measure single-request latency at different N
    log "Single-request latency scaling:"
    for n in 100000 500000 1000000 2000000 5000000 10000000; do
        local result=$(curl -s "http://127.0.0.1:$SERVICE_PORT/work?n=$n")
        local us=$(echo "$result" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['elapsed_us'])")
        log "  n=$n  latency=${us}us"
    done

    # Find max throughput at our N
    log "Max throughput test at n=$WORK_N (10s):"
    echo "GET http://127.0.0.1:$SERVICE_PORT/work?n=$WORK_N" | \
        vegeta attack -duration=10s -rate=0 -max-workers=1 -workers=1 | \
        vegeta report -type=text > "$RESULTS_DIR/characterize_maxrate.txt" 2>&1
    cat "$RESULTS_DIR/characterize_maxrate.txt"

    # Find the right rate: ~80% of max throughput
    local max_rps=$(grep "Throughput" "$RESULTS_DIR/characterize_maxrate.txt" | awk '{print $2}')
    RATE=$(python3 -c "print(int(float('$max_rps') * 0.8))")
    log "Max RPS: $max_rps, campaign rate: $RATE req/s"

    # CPU time per request at our N
    local req_us=$(curl -s "http://127.0.0.1:$SERVICE_PORT/work?n=$WORK_N" | \
        python3 -c "import sys,json; print(json.load(sys.stdin)['elapsed_us'])")
    local cpu_pct=$(python3 -c "print(f'{$RATE * $req_us / 1_000_000 * 100:.1f}')")
    log "Per-request CPU: ${req_us}us, total CPU at ${RATE}rps: ${cpu_pct}% of one core"

    # Set quotas based on actual CPU demand
    local demand_us=$(python3 -c "print(int($RATE * $req_us))")
    QUOTA_B=$(python3 -c "print(f'{int($demand_us * 1.5)} 100000')")  # 150% of demand
    QUOTA_C=$(python3 -c "print(f'{int($demand_us * 1.05)} 100000')") # 105% of demand
    QUOTA_D=$(python3 -c "print(f'{int($demand_us * 0.6)} 100000')")  # 60% of demand
    QUOTA_F="$QUOTA_B"

    log "Quotas (quota period=100000us):"
    log "  A: max (no limit)"
    log "  B: $QUOTA_B (150% of demand)"
    log "  C: $QUOTA_C (105% of demand)"
    log "  D: $QUOTA_D (60% of demand)"
    log "  F: $QUOTA_F (corrected = B)"

    kill $svc_pid 2>/dev/null; wait $svc_pid 2>/dev/null || true
    sleep $COOLDOWN_SEC

    # Save characterization
    cat > "$RESULTS_DIR/characterization.json" << CEOF
{
    "work_n": $WORK_N,
    "per_request_us": $req_us,
    "max_rps": $max_rps,
    "campaign_rate": $RATE,
    "cpu_demand_pct": $cpu_pct,
    "demand_us_per_sec": $demand_us,
    "quotas": {
        "A": "max 100000",
        "B": "$QUOTA_B",
        "C": "$QUOTA_C",
        "D": "$QUOTA_D",
        "F": "$QUOTA_F"
    }
}
CEOF
    log "Characterization saved to $RESULTS_DIR/characterization.json"
}

# --- Phase 1: Main scenarios ---
run_main_scenarios() {
    log "=== PHASE 1: Main scenarios (A-D, F) ==="
    local scenarios=("A:$QUOTA_A" "B:$QUOTA_B" "C:$QUOTA_C" "D:$QUOTA_D" "F:$QUOTA_F")

    for rep in $(seq 1 $REPS); do
        log "--- Repetition $rep/$REPS ---"
        for scenario_spec in "${scenarios[@]}"; do
            local name="${scenario_spec%%:*}"
            local quota="${scenario_spec#*:}"
            local tag="${name}_r${rep}"
            log "Running scenario $name (quota=$quota) rep $rep"

            bash "$SCRIPT_DIR/run-scenario.sh" \
                --name "$tag" \
                --port "$SERVICE_PORT" \
                --service-cpu "$SERVICE_CPU" \
                --load-cpu "$LOAD_CPU" \
                --binary "$BINARY" \
                --work-n "$WORK_N" \
                --rate "$RATE" \
                --warmup "$WARMUP_SEC" \
                --duration "$MEASURE_SEC" \
                --quota "$quota" \
                --cgroup "$CGROUP_NAME" \
                --results-dir "$RESULTS_DIR"

            log "Cooldown ${COOLDOWN_SEC}s..."
            sleep $COOLDOWN_SEC
        done
    done
}

# --- Phase 2: Burst scenario ---
run_burst_scenarios() {
    log "=== PHASE 2: Burst scenarios ==="

    # E1: burst without CPU limit (control)
    local burst_rate=$((RATE * 3))
    local burst_duration=2
    local calm_duration=8

    for rep in $(seq 1 $REPS); do
        log "--- Burst rep $rep/$REPS ---"

        # E_control: burst without limit
        log "E_control: burst at ${burst_rate}rps, no CPU limit"
        bash "$SCRIPT_DIR/run-scenario.sh" \
            --name "E_control_r${rep}" \
            --port "$SERVICE_PORT" \
            --service-cpu "$SERVICE_CPU" \
            --load-cpu "$LOAD_CPU" \
            --binary "$BINARY" \
            --work-n "$WORK_N" \
            --rate "$burst_rate" \
            --warmup "$WARMUP_SEC" \
            --duration "$((burst_duration + calm_duration))" \
            --quota "max" \
            --cgroup "$CGROUP_NAME" \
            --results-dir "$RESULTS_DIR"
        sleep $COOLDOWN_SEC

        # E: burst with near-limit quota
        log "E: burst at ${burst_rate}rps, quota=$QUOTA_C"
        bash "$SCRIPT_DIR/run-scenario.sh" \
            --name "E_throttled_r${rep}" \
            --port "$SERVICE_PORT" \
            --service-cpu "$SERVICE_CPU" \
            --load-cpu "$LOAD_CPU" \
            --binary "$BINARY" \
            --work-n "$WORK_N" \
            --rate "$burst_rate" \
            --warmup "$WARMUP_SEC" \
            --duration "$((burst_duration + calm_duration))" \
            --quota "$QUOTA_C" \
            --cgroup "$CGROUP_NAME" \
            --results-dir "$RESULTS_DIR"
        sleep $COOLDOWN_SEC
    done
}

# --- Phase 3: Transition experiment ---
run_transition() {
    log "=== PHASE 3: Transition experiment ==="
    for rep in $(seq 1 $REPS); do
        log "--- Transition rep $rep/$REPS ---"
        bash "$SCRIPT_DIR/run-transition.sh" \
            --port "$SERVICE_PORT" \
            --service-cpu "$SERVICE_CPU" \
            --load-cpu "$LOAD_CPU" \
            --binary "$BINARY" \
            --work-n "$WORK_N" \
            --rate "$RATE" \
            --quota-before "$QUOTA_D" \
            --quota-after "$QUOTA_B" \
            --phase-sec 30 \
            --cgroup "$CGROUP_NAME" \
            --results-dir "$RESULTS_DIR" \
            --tag "transition_r${rep}"
        sleep $COOLDOWN_SEC
    done
}

# --- Main ---
main() {
    log "=== throttle-lab Campaign ==="
    log "Started at $(timestamp)"
    log "Binary: $BINARY"
    log "Service CPU: $SERVICE_CPU, Load CPU: $LOAD_CPU"

    # Record environment
    uname -a > "$RESULTS_DIR/environment.txt"
    lscpu >> "$RESULTS_DIR/environment.txt"
    echo "---" >> "$RESULTS_DIR/environment.txt"
    cat /sys/fs/cgroup/cpu.max >> "$RESULTS_DIR/environment.txt" 2>/dev/null || true

    # Check ancestor cgroup limits (CTO adjustment #9)
    log "Checking ancestor cgroup cpu.max..."
    local cg_path="/sys/fs/cgroup"
    while [ "$cg_path" != "/" ]; do
        if [ -f "$cg_path/cpu.max" ]; then
            local cmax=$(cat "$cg_path/cpu.max")
            log "  $cg_path/cpu.max = $cmax"
            echo "$cg_path/cpu.max = $cmax" >> "$RESULTS_DIR/environment.txt"
        fi
        cg_path=$(dirname "$cg_path")
    done

    characterize
    run_main_scenarios
    run_burst_scenarios
    run_transition

    log "=== Campaign complete at $(timestamp) ==="
    log "Results in $RESULTS_DIR/"
    ls -la "$RESULTS_DIR/"
}

main "$@" 2>&1 | tee "$RESULTS_DIR/campaign_$(timestamp).log"

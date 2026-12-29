#!/usr/bin/env bash
set -euo pipefail

CGROUP_PATH="${1:?Usage: collect-metrics.sh <cgroup-path> <output-file> [interval_ms]}"
OUTPUT="${2:?Usage: collect-metrics.sh <cgroup-path> <output-file> [interval_ms]}"
INTERVAL_MS="${3:-250}"
INTERVAL_S=$(echo "scale=3; $INTERVAL_MS / 1000" | bc)

CPU_STAT="$CGROUP_PATH/cpu.stat"
CPU_MAX="$CGROUP_PATH/cpu.max"
CPU_PSI="$CGROUP_PATH/cpu.pressure"

if [ ! -f "$CPU_STAT" ]; then
    echo "ERROR: $CPU_STAT not found" >&2
    exit 1
fi

echo "ts_mono_ns,ts_wall_us,nr_periods,nr_throttled,throttled_usec,cpu_max_quota,cpu_max_period,psi_some_total_us,psi_full_total_us" > "$OUTPUT"

get_mono_ns() {
    local line
    read -r line < /proc/timer_list 2>/dev/null || true
    if [[ "$line" =~ now\ at\ ([0-9]+)\ nsecs ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        date +%s%N
    fi
}

while true; do
    MONO_NS=$(date +%s%N)
    WALL_US=$(date +%s%6N)

    NR_PERIODS=0
    NR_THROTTLED=0
    THROTTLED_USEC=0
    while IFS=' ' read -r key val; do
        case "$key" in
            nr_periods) NR_PERIODS="$val" ;;
            nr_throttled) NR_THROTTLED="$val" ;;
            throttled_usec) THROTTLED_USEC="$val" ;;
        esac
    done < "$CPU_STAT"

    CPU_MAX_Q="-1"
    CPU_MAX_P="100000"
    if [ -f "$CPU_MAX" ]; then
        read -r q p < "$CPU_MAX"
        CPU_MAX_Q="$q"
        CPU_MAX_P="$p"
    fi

    PSI_SOME=0
    PSI_FULL=0
    if [ -f "$CPU_PSI" ]; then
        while IFS= read -r line; do
            if [[ "$line" =~ ^some.*total=([0-9]+) ]]; then
                PSI_SOME="${BASH_REMATCH[1]}"
            elif [[ "$line" =~ ^full.*total=([0-9]+) ]]; then
                PSI_FULL="${BASH_REMATCH[1]}"
            fi
        done < "$CPU_PSI"
    fi

    echo "$MONO_NS,$WALL_US,$NR_PERIODS,$NR_THROTTLED,$THROTTLED_USEC,$CPU_MAX_Q,$CPU_MAX_P,$PSI_SOME,$PSI_FULL" >> "$OUTPUT"

    sleep "$INTERVAL_S"
done

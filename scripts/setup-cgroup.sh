#!/usr/bin/env bash
set -euo pipefail

CGROUP_NAME="throttle-lab"
CGROUP_PATH="/sys/fs/cgroup/$CGROUP_NAME"

ACTION="${1:-status}"
QUOTA="${2:-}"
PERIOD="${3:-100000}"

check_ancestors() {
    local path="$CGROUP_PATH"
    echo "=== Ancestor cgroup cpu.max ==="
    while [ "$path" != "/sys/fs/cgroup" ]; do
        path="$(dirname "$path")"
        if [ -f "$path/cpu.max" ]; then
            echo "  $path/cpu.max: $(cat "$path/cpu.max")"
        fi
    done
}

case "$ACTION" in
    create)
        if [ ! -d "$CGROUP_PATH" ]; then
            sudo mkdir "$CGROUP_PATH"
            echo "+cpu +cpuset" | sudo tee "$CGROUP_PATH/cgroup.subtree_control" > /dev/null 2>&1 || true
            echo "Created $CGROUP_PATH"
        else
            echo "$CGROUP_PATH already exists"
        fi
        check_ancestors
        ;;

    set)
        if [ -z "$QUOTA" ]; then
            echo "Usage: setup-cgroup.sh set <quota_us> [period_us]"
            echo "  quota_us=max for unlimited"
            exit 1
        fi
        echo "$QUOTA $PERIOD" | sudo tee "$CGROUP_PATH/cpu.max"
        echo "Set cpu.max to $QUOTA $PERIOD"
        ;;

    unlimited)
        echo "max 100000" | sudo tee "$CGROUP_PATH/cpu.max"
        echo "Set cpu.max to unlimited"
        ;;

    add)
        PID="${2:?Usage: setup-cgroup.sh add <pid>}"
        echo "$PID" | sudo tee "$CGROUP_PATH/cgroup.procs"
        echo "Added PID $PID to $CGROUP_NAME"
        ;;

    status)
        if [ -d "$CGROUP_PATH" ]; then
            echo "=== $CGROUP_PATH ==="
            echo "cpu.max: $(cat "$CGROUP_PATH/cpu.max" 2>/dev/null || echo 'N/A')"
            echo "cpu.stat:"
            cat "$CGROUP_PATH/cpu.stat" 2>/dev/null || echo "  N/A"
            echo "cgroup.procs: $(cat "$CGROUP_PATH/cgroup.procs" 2>/dev/null | wc -l) processes"
            if [ -f "$CGROUP_PATH/cpu.pressure" ]; then
                echo "cpu.pressure:"
                cat "$CGROUP_PATH/cpu.pressure"
            fi
            check_ancestors
        else
            echo "$CGROUP_PATH does not exist"
        fi
        ;;

    remove)
        if [ -d "$CGROUP_PATH" ]; then
            sudo rmdir "$CGROUP_PATH" 2>/dev/null || echo "Cannot remove (processes still inside?)"
        fi
        ;;

    *)
        echo "Usage: setup-cgroup.sh {create|set|unlimited|add|status|remove} [args...]"
        exit 1
        ;;
esac

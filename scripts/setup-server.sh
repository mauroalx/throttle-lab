#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
export PATH="$HOME/bin:$PATH"

echo "=== throttle-lab server setup ==="

# 1. Install vegeta
mkdir -p ~/bin
if ! vegeta --version 2>/dev/null; then
    echo "Installing vegeta..."
    curl -sL https://github.com/tsenart/vegeta/releases/download/v12.12.0/vegeta_12.12.0_linux_amd64.tar.gz \
        | tar xz -C ~/bin vegeta
    chmod +x ~/bin/vegeta
    echo "Installed: $(vegeta --version)"
else
    echo "vegeta already installed: $(vegeta --version)"
fi

# 2. Verify binary works
echo "=== Binary check ==="
"$PROJECT_DIR/throttle-lab" --help 2>&1 || true
PORT=19999 timeout 2 "$PROJECT_DIR/throttle-lab" &
sleep 1
curl -s http://127.0.0.1:19999/health || echo "health check failed"
kill %1 2>/dev/null; wait 2>/dev/null || true

# 3. Check cgroup v2
echo "=== cgroup v2 ==="
if mount | grep -q "cgroup2"; then
    echo "cgroup2 mounted"
    cat /sys/fs/cgroup/cgroup.controllers
else
    echo "ERROR: cgroup v2 not available"
    exit 1
fi

# 4. CPU topology
echo "=== CPU topology ==="
lscpu | grep -E "^(Model name|CPU\(s\)|Thread|Core|Socket|NUMA)"
echo ""
echo "Thread siblings (SMT pairs):"
for cpu in /sys/devices/system/cpu/cpu[0-9]*/topology/thread_siblings_list; do
    cpuid=$(echo "$cpu" | grep -oP 'cpu\K[0-9]+')
    echo "  CPU $cpuid: $(cat $cpu)"
done | sort -t' ' -k2 -n | uniq

# 5. Check for important workloads on candidate CPUs
echo "=== CPU 4 and 6 load (candidate) ==="
mpstat -P 4,6 1 1 2>/dev/null || echo "mpstat not available (install sysstat)"

# 6. Check ancestor cgroup limits
echo "=== Root cgroup cpu.max ==="
cat /sys/fs/cgroup/cpu.max 2>/dev/null || echo "N/A"

echo ""
echo "=== Setup complete ==="
echo "Versions:"
echo "  vegeta: $(vegeta --version 2>&1)"
echo "  kernel: $(uname -r)"
echo "  bc: $(which bc 2>/dev/null && echo 'ok' || echo 'missing - install bc')"
echo "  mpstat: $(which mpstat 2>/dev/null && echo 'ok' || echo 'missing - install sysstat')"
echo "  curl: $(which curl 2>/dev/null && echo 'ok' || echo 'missing')"

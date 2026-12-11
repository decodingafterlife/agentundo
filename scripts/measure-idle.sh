#!/bin/sh
# Measures the installed agent at rest: CPU time, memory and wakeups over a window.
# Usage: scripts/measure-idle.sh [seconds]   (default 300)
set -eu
seconds="${1:-300}"
pid=$(pgrep -x AgentUndoAgent || true)
if [ -z "$pid" ]; then
    echo "AgentUndoAgent is not running" >&2
    exit 1
fi
cpu() { ps -o time= -p "$pid" | awk -F'[:.]' '{ if (NF == 3) print ($1 * 60 + $2) + $3 / 100; else print ($1 * 3600 + $2 * 60 + $3) + $4 / 100 }'; }
before=$(cpu)
sample=$(mktemp)
trap 'rm -f "$sample"' EXIT
echo "Measuring AgentUndoAgent (pid $pid) for $seconds s; leave the watched folders alone."
top -l 2 -s "$seconds" -pid "$pid" -stats pid,cpu,mem,idlew,power | tail -1 > "$sample" &
top_pid=$!
sleep "$seconds"
wait "$top_pid" || true
after=$(cpu)
awk -v b="$before" -v a="$after" -v s="$seconds" 'BEGIN { printf "CPU: %.3f s over %d s (%.4f%%; budget 0.1%%)\n", a - b, s, (a - b) * 100 / s }'
echo "top (pid, cpu %, memory, idle wakeups, power):"
cat "$sample"

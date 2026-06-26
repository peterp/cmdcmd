#!/usr/bin/env bash
set -euo pipefail

APP_NAME="cmdcmd"
PID="${1:-}"

if [[ -z "$PID" ]]; then
  PID="$(pgrep -x "$APP_NAME" | head -1 || true)"
fi

if [[ -z "$PID" ]]; then
  echo "cmdcmd is not running" >&2
  exit 1
fi

OUT_DIR="${TMPDIR:-/tmp}/cmdcmd-perf-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT_DIR"

echo "cmdcmd perf audit"
echo "pid: $PID"
echo "output: $OUT_DIR"
echo

echo "== ps ==" | tee "$OUT_DIR/summary.txt"
ps -o pid,ppid,%cpu,%mem,rss,vsz,time,command -p "$PID" | tee -a "$OUT_DIR/summary.txt"

echo | tee -a "$OUT_DIR/summary.txt"
echo "== vmmap summary ==" | tee -a "$OUT_DIR/summary.txt"
vmmap -summary "$PID" > "$OUT_DIR/vmmap-summary.txt" 2>&1 || true
grep -E "Physical footprint" "$OUT_DIR/vmmap-summary.txt" | tee -a "$OUT_DIR/summary.txt" || true
tail -60 "$OUT_DIR/vmmap-summary.txt" | tee -a "$OUT_DIR/summary.txt"

echo | tee -a "$OUT_DIR/summary.txt"
echo "== 3s sample ==" | tee -a "$OUT_DIR/summary.txt"
sample "$PID" 3 -file "$OUT_DIR/sample.txt" >/dev/null 2>&1 || true
if [[ -s "$OUT_DIR/sample.txt" ]]; then
  grep -E "^Call graph|^Total number|^Sort by|^Process:" "$OUT_DIR/sample.txt" | tee -a "$OUT_DIR/summary.txt" || true
else
  echo "sample unavailable" | tee -a "$OUT_DIR/summary.txt"
fi

echo | tee -a "$OUT_DIR/summary.txt"
echo "== recent cmdcmd log ==" | tee -a "$OUT_DIR/summary.txt"
tail -80 /tmp/cmdcmd.log > "$OUT_DIR/cmdcmd.log" 2>/dev/null || true
tail -20 "$OUT_DIR/cmdcmd.log" | tee -a "$OUT_DIR/summary.txt" || true

echo
echo "Wrote $OUT_DIR"

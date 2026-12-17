#!/usr/bin/env bash
set -euo pipefail

APP_PATH="${APP_PATH:-build/Build/Products/Release/Fukuro.app}"
BIN_PATH="$APP_PATH/Contents/MacOS/Fukuro"

print_footprint_summary() {
    local pid="$1"
    local label="$2"
    local out
    out="$(footprint -p "$pid" 2>&1 || true)"

    local phys peak malloc_small malloc_tiny
    phys="$(printf '%s\n' "$out" | awk '/phys_footprint:/ {print $2, $3; exit}')"
    peak="$(printf '%s\n' "$out" | awk '/phys_footprint_peak:/ {print $2, $3; exit}')"
    malloc_small="$(printf '%s\n' "$out" | awk '/MALLOC_SMALL/ {print $1, $2; exit}')"
    malloc_tiny="$(printf '%s\n' "$out" | awk '/MALLOC_TINY/ {print $1, $2; exit}')"

    printf "%-12s | phys: %-12s | peak: %-12s | MALLOC_SMALL: %-10s | MALLOC_TINY: %-10s\n" \
        "$label" "${phys:-n/a}" "${peak:-n/a}" "${malloc_small:-0 B}" "${malloc_tiny:-0 B}"
}

if [[ "${1:-}" == "--running" ]]; then
    pid="$(pgrep -x Fukuro | head -n 1 || true)"
    if [[ -z "$pid" ]]; then
        echo "Fukuro is not running." >&2
        exit 1
    fi
    echo "Measuring running Fukuro (PID $pid)..."
    footprint -p "$pid"
    exit 0
fi

if [[ ! -x "$BIN_PATH" ]]; then
    echo "Release binary not found at $BIN_PATH. Run 'make build' first." >&2
    exit 1
fi

echo "App bundle size: $(du -sh "$APP_PATH" | awk '{print $1}')"
echo "Running 5-phase memory benchmark (launch -> ai_scan -> home_scan -> popover -> idle)..."
echo "----------------------------------------------------------------------------------------"

fifo="$(mktemp -u /tmp/fukuro-bench.XXXXXX)"
mkfifo "$fifo"
cleanup() {
    rm -f "$fifo"
    if [[ -n "${app_pid:-}" ]] && kill -0 "$app_pid" 2>/dev/null; then
        kill "$app_pid" 2>/dev/null || true
    fi
}
trap cleanup EXIT

FUKURO_BENCHMARK=1 "$BIN_PATH" > "$fifo" 2>/dev/null &
app_pid=$!

while IFS= read -r line; do
    case "$line" in
        BENCHMARK_PHASE:*)
            phase="${line#BENCHMARK_PHASE:}"
            print_footprint_summary "$app_pid" "$phase"
            ;;
        BENCHMARK_INFO:*)
            info="${line#BENCHMARK_INFO:}"
            echo "  info: $info"
            ;;
    esac
done < "$fifo"

wait "$app_pid" 2>/dev/null || true
echo "----------------------------------------------------------------------------------------"
echo "Done."

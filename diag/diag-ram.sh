#!/usr/bin/env bash
set -uo pipefail

if [ -z "${DIAG_OUT_DIR:-}" ]; then
    CUR_DIR="$(pwd)"
    if [[ "$CUR_DIR" == "/" || "$CUR_DIR" == "/root" || "$CUR_DIR" == "/home" ]]; then
        DIAG_OUT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/results"
    else
        DIAG_OUT_DIR="$CUR_DIR/results"
    fi
fi
mkdir -p "$DIAG_OUT_DIR"
TS="${TS:-$(date +"%Y-%m-%d_%H%M")}"
LOG_FILE="$DIAG_OUT_DIR/${TS}_ram.log"

exec > >(tee -a "$LOG_FILE") 2>&1

SUDO=""
PRIV_MODE="none"
if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    PRIV_MODE="root"
elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    SUDO="sudo -n"
    PRIV_MODE="sudo-nopass"
else
    PRIV_MODE="none"
fi

echo "=== RAM & Memory Diagnostic (16 GB DDR4) ==="
echo "Timestamp: $(date)"
echo "Output Directory: $DIAG_OUT_DIR"
echo "Output Log: $LOG_FILE"
case "$PRIV_MODE" in
    root)
        echo "Running as root; full diagnostics available."
        ;;
    sudo-nopass)
        echo "Running as non-root with passwordless sudo; privileged sections use 'sudo -n'."
        ;;
    none)
        echo "WARNING: running without root and without passwordless sudo. SMART, dmesg, full PCIe/kernel logs will be SKIPPED. Re-run with: sudo ./diag-all.sh"
        ;;
esac
echo ""

for cmd in free vmstat ps swapon; do
    if ! command -v "$cmd" &>/dev/null; then
        echo "WARNING: Required command '$cmd' not found."
    fi
done

echo "--- 1. Memory Usage (free -h) ---"
if command -v free &>/dev/null; then
    free -h
else
    echo "free not available."
fi
echo ""

echo "--- 2. Swap Details (swapon --show) ---"
if command -v swapon &>/dev/null; then
    swapon --show || echo "swapon --show failed or no swap active."
else
    echo "swapon not available."
fi
echo ""

echo "--- 3. Key Meminfo Details ---"
if [ -f /proc/meminfo ]; then
    grep -E 'MemTotal|MemFree|MemAvailable|Buffers|Cached|SwapTotal|SwapFree|Dirty|Writeback' /proc/meminfo
else
    echo "/proc/meminfo not available."
fi
echo ""

echo "--- 4. Virtual Memory Stat (vmstat 1 3) ---"
if command -v vmstat &>/dev/null; then
    vmstat 1 3
else
    echo "vmstat not available."
fi
echo ""

echo "--- 5. Top RAM Consuming Processes ---"
if command -v ps &>/dev/null; then
    echo "Top 10 RAM processes:"
    ps -eo pid,ppid,%cpu,%mem,rss,args --sort=-%mem | head -n 11 | awk '
        NR==1 { print; next }
        {
            rss_mb = sprintf("%.1fMB", $5/1024);
            args = $6;
            for (i=7; i<=NF; i++) args = args " " $i;
            printf "%-6s %-6s %-6s %-6s %-8s %s\n", $1, $2, $3, $4, rss_mb, args
        }
    '
else
    echo "ps not available."
fi
echo ""

echo "--- 6. Recent OOM (Out Of Memory) Events ---"
if [[ "$PRIV_MODE" == "none" ]]; then
    echo "SKIPPED (needs root/sudo): dmesg / journalctl -k (kernel logs restricted without root/sudo)."
else
    OOM_LOGS=""
    if command -v dmesg &>/dev/null; then
        OOM_LOGS=$(timeout 3 ${SUDO} dmesg 2>/dev/null | grep -iE 'oom-killer|out of memory|invoked oom-killer|killed process' | tail -n 15 || echo "")
    fi
    if [ -z "$OOM_LOGS" ] && command -v journalctl &>/dev/null; then
        OOM_LOGS=$(timeout 5 ${SUDO} journalctl -k -n 200 --no-pager 2>/dev/null | grep -iE 'oom-killer|out of memory|invoked oom-killer|killed process' | tail -n 15 || echo "")
    fi

    if [ -n "$OOM_LOGS" ]; then
        echo "WARNING: OOM events detected in kernel log:"
        echo "$OOM_LOGS"
    else
        echo "No recent OOM events found."
    fi
fi

echo ""
echo "RAM diagnostic log saved to: $LOG_FILE"

if [[ ${EUID:-$(id -u)} -eq 0 && -n "${SUDO_USER:-}" ]]; then
    chown -R "$SUDO_USER":"$SUDO_USER" "$DIAG_OUT_DIR" 2>/dev/null || true
fi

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
LOG_FILE="$DIAG_OUT_DIR/${TS}_cpu.log"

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

echo "=== CPU Diagnostic (AMD Ryzen 5 3600X) ==="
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

for cmd in lscpu sensors ps; do
    if ! command -v "$cmd" &>/dev/null; then
        echo "WARNING: Required command '$cmd' not found."
    fi
done

echo "--- 1. Uptime & Load Average ---"
if command -v uptime &>/dev/null; then
    uptime
else
    [ -f /proc/loadavg ] && echo "Load Average: $(cat /proc/loadavg)"
fi
echo ""

echo "--- 2. CPU Info ---"
if command -v lscpu &>/dev/null; then
    lscpu | grep -E 'Model name|Architecture|CPU\(s\):|Thread\(s\) per core|Core\(s\) per socket|Socket\(s\):|CPU MHz|CPU max MHz|CPU min MHz'
else
    echo "lscpu not available."
fi
echo ""

echo "--- 3. CPU Frequencies & Governor ---"
GOV_FOUND=0
if [ -f /sys/devices/system/cpu/cpufreq/policy0/scaling_governor ]; then
    echo "Governor (policy0): $(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_governor 2>/dev/null || echo "N/A")"
    GOV_FOUND=1
elif [ -d /sys/devices/system/cpu/cpu0/cpufreq ]; then
    echo "Governor (cpu0): $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo "N/A")"
    GOV_FOUND=1
else
    echo "cpufreq scaling governor path not found."
fi

echo "Current Frequencies (MHz):"
for cpu in /sys/devices/system/cpu/cpu[0-9]*; do
    if [ -f "$cpu/cpufreq/scaling_cur_freq" ]; then
        f=$(cat "$cpu/cpufreq/scaling_cur_freq")
        mhz=$(( f / 1000 ))
        echo "  $(basename "$cpu"): ${mhz} MHz"
    elif [ -f "$cpu/cpufreq/cpuinfo_cur_freq" ]; then
        f=$(cat "$cpu/cpufreq/cpuinfo_cur_freq")
        mhz=$(( f / 1000 ))
        echo "  $(basename "$cpu"): ${mhz} MHz (info)"
    fi
done
echo ""

echo "--- 4. Temperatures (k10temp / sensors) ---"
if command -v sensors &>/dev/null; then
    timeout 3 sensors 2>/dev/null | grep -A10 -iE 'k10temp|coretemp|cpu' || timeout 3 sensors 2>/dev/null || echo "sensors output unavailable or timed out."
else
    echo "sensors not available."
fi
echo ""

echo "--- 5. Thermal / Throttling / MCE Kernel Errors ---"
if [[ "$PRIV_MODE" == "none" ]]; then
    echo "SKIPPED (needs root/sudo): dmesg / journalctl -k (kernel logs restricted without root/sudo)."
else
    DMESG_CPU=""
    if command -v dmesg &>/dev/null; then
        DMESG_CPU=$(timeout 3 ${SUDO} dmesg 2>/dev/null | grep -iE 'mce|thermal|throttle|overheat|processor event|hardware error' | tail -n 20 || echo "")
    fi
    if [ -z "$DMESG_CPU" ] && command -v journalctl &>/dev/null; then
        DMESG_CPU=$(timeout 5 ${SUDO} journalctl -k -n 200 --no-pager 2>/dev/null | grep -iE 'mce|thermal|throttle|overheat|processor event|hardware error' | tail -n 20 || echo "")
    fi

    if [ -n "$DMESG_CPU" ]; then
        echo "$DMESG_CPU"
    else
        echo "No recent CPU thermal/MCE errors found."
    fi
fi
echo ""

echo "--- 6. Top CPU Consuming Processes ---"
if command -v ps &>/dev/null; then
    echo "Top 10 CPU processes:"
    ps -eo pid,ppid,%cpu,%mem,cmd --sort=-%cpu | head -n 11
else
    echo "ps not available."
fi

echo ""
echo "CPU diagnostic log saved to: $LOG_FILE"

if [[ ${EUID:-$(id -u)} -eq 0 && -n "${SUDO_USER:-}" ]]; then
    chown -R "$SUDO_USER":"$SUDO_USER" "$DIAG_OUT_DIR" 2>/dev/null || true
fi

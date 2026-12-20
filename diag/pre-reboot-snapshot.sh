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
TS_FULL="$(date +"%Y-%m-%d_%H%M%S")"
LOG_FILE="$DIAG_OUT_DIR/pre_reboot_${TS_FULL}.log"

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

echo "=================================================="
echo "    PRE-REBOOT SYSTEM SNAPSHOT                    "
echo "=================================================="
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

echo "--- 1. Uptime ---"
uptime || echo "uptime unavailable."
echo ""

echo "--- 2. Processes in D State (Hung / Uninterruptible Sleep) ---"
if command -v ps &>/dev/null; then
    D_PROCS=$(ps -eo pid,stat,cmd | awk '$2 ~ /D/ {print}')
    if [ -n "$D_PROCS" ]; then
        echo "WARNING: Found processes in D state:"
        echo "$D_PROCS"
    else
        echo "No processes currently in D state."
    fi
else
    echo "ps unavailable."
fi
echo ""

echo "--- 3. GPU VRAM & Status ---"
if [ -d /sys/class/drm ]; then
    for card_dir in /sys/class/drm/card[0-9]*; do
        if [ -d "$card_dir" ] && [[ "$(basename "$card_dir")" =~ ^card[0-9]+$ ]] && [ -d "$card_dir/device" ]; then
            echo "Card: $(basename "$card_dir")"
            dev="$card_dir/device"
            [ -f "$dev/gpu_busy_percent" ] && echo "  GPU Busy %: $(cat "$dev/gpu_busy_percent" 2>/dev/null || echo "N/A")"
            if [ -f "$dev/mem_info_vram_used" ]; then
                vram_used_bytes=$(cat "$dev/mem_info_vram_used" 2>/dev/null || echo "0")
                vram_used_human=$(numfmt --to=iec-i --suffix=B < "$dev/mem_info_vram_used" 2>/dev/null || echo "$vram_used_bytes")
                echo "  VRAM Used:  $vram_used_human ($vram_used_bytes bytes)"
            fi
        fi
    done
else
    echo "/sys/class/drm not available."
fi
echo ""

echo "--- 4. Temperatures & Sensors (amdgpu / k10temp) ---"
if command -v sensors &>/dev/null; then
    timeout 3 sensors 2>/dev/null | grep -A10 -iE 'amdgpu|k10temp|coretemp|cpu' || timeout 3 sensors 2>/dev/null || echo "sensors timed out or unavailable."
else
    echo "sensors not available."
fi
echo ""

echo "--- 5. Ollama Status (timeout 5s) ---"
if command -v ollama &>/dev/null; then
    timeout 5 ollama ps 2>/dev/null || echo "Ollama ps timed out or unresponsive."
else
    echo "ollama command not found."
fi
echo ""

echo "--- 6. Recent Kernel Logs (dmesg / journalctl -k) ---"
if [[ "$PRIV_MODE" == "none" ]]; then
    echo "SKIPPED (needs root/sudo): dmesg / journalctl -k (kernel logs restricted without root/sudo)."
else
    if command -v dmesg &>/dev/null; then
        echo "Last 50 lines of dmesg:"
        timeout 3 ${SUDO} dmesg 2>/dev/null | tail -n 50 || echo "dmesg restricted or timed out."
    elif command -v journalctl &>/dev/null; then
        echo "Last 50 lines of kernel journal (journalctl -k):"
        timeout 5 ${SUDO} journalctl -k -n 50 --no-pager 2>/dev/null || echo "journalctl kernel log restricted."
    fi
fi
echo ""

echo "--- 7. Syncing Filesystems ---"
sync && echo "Filesystems synced successfully."

echo "=================================================="
echo "Pre-reboot snapshot saved to: $LOG_FILE"
echo "System is ready for reboot."
echo "=================================================="

if [[ ${EUID:-$(id -u)} -eq 0 && -n "${SUDO_USER:-}" ]]; then
    chown -R "$SUDO_USER":"$SUDO_USER" "$DIAG_OUT_DIR" 2>/dev/null || true
fi

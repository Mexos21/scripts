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
LOG_FILE="$DIAG_OUT_DIR/${TS}_crash.log"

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

echo "=== Crash & System Health Check ==="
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

for cmd in journalctl systemctl ps; do
    if ! command -v "$cmd" &>/dev/null; then
        echo "WARNING: Required command '$cmd' not found."
    fi
done

echo "--- 0. Recent Boots & Reboots ---"
if command -v journalctl &>/dev/null; then
    ${SUDO} journalctl --list-boots --no-pager 2>/dev/null || echo "journalctl --list-boots unavailable."
fi
if command -v last &>/dev/null; then
    echo "--> Last reboots (last -x reboot):"
    last -x reboot 2>/dev/null | head -n 20 || echo "last command output unavailable."
fi
echo ""

echo "--- 1. Previous Boot Analysis (journalctl -b -1) ---"
if [[ "$PRIV_MODE" == "none" ]]; then
    echo "SKIPPED (needs root/sudo): journalctl -b -1 (restricted without root/sudo)."
else
    if command -v journalctl &>/dev/null; then
        if ${SUDO} journalctl -b -1 &>/dev/null; then
            echo "Checking previous boot (-b -1) for critical errors..."
            echo "--> Critical errors (prio 0..3 - emerg, alert, crit, err):"
            ${SUDO} journalctl -b -1 -p 0..3 --no-pager 2>/dev/null || echo "No prio 0..3 logs or restricted."
            
            echo "--> Unclean shutdowns / OOM / Panic / Watchdog:"
            ${SUDO} journalctl -b -1 --no-pager 2>/dev/null | grep -iE 'oom|killed|panic|watchdog|fsck|error|fail' || echo "No critical OOM/panic/fsck patterns found in previous boot."
            
            echo "--> AMD GPU errors (ring, timeout, reset, atombios, -110, -22):"
            ${SUDO} journalctl -b -1 --no-pager 2>/dev/null | grep -iE 'ring|timeout|gpu reset|atombios|-110|-22|amdgpu' || echo "No AMD GPU error patterns found."
            
            echo "--> ATA / Storage errors (PHYRdyChg, hard reset, FPDMA):"
            ${SUDO} journalctl -b -1 --no-pager 2>/dev/null | grep -iE 'phyredychg|hard reset|fpdma|ata.*error' || echo "No ATA error patterns found."
            
            echo "--> Filesystem fsck & ext4 recovery messages:"
            ${SUDO} journalctl -b -1 -u 'systemd-fsck*' --no-pager 2>/dev/null || echo "No systemd-fsck unit logs for previous boot."
            ${SUDO} journalctl -b -1 --no-pager 2>/dev/null | grep -iE 'ext4.*recovery|ext4-fs error|ext4.*clean' || echo "No ext4 recovery/error messages found."
        else
            echo "NOTE: No previous boot (-b -1) journal entries available (persistent journal may not be enabled or freshly booted)."
        fi
    else
        echo "journalctl not available."
    fi
fi
echo ""

echo "--- 2. Current Boot: Failed Systemd Units ---"
if command -v systemctl &>/dev/null; then
    systemctl --failed --no-pager || echo "Failed units check skipped/unavailable."
else
    echo "systemctl not available."
fi
echo ""

echo "--- 3. Processes in D State (Uninterruptible Sleep / Hung) ---"
if command -v ps &>/dev/null; then
    D_PROCS=$(ps -eo pid,stat,cmd | awk '$2 ~ /D/ {print}')
    if [ -n "$D_PROCS" ]; then
        echo "WARNING: Found processes in D state:"
        echo "$D_PROCS"
    else
        echo "No processes currently in D state."
    fi
else
    echo "ps not available."
fi
echo ""

echo "--- 4. Docker & Ollama Service Status ---"
if command -v systemctl &>/dev/null; then
    echo "Docker service:"
    systemctl is-active docker &>/dev/null && echo "  Docker: active" || echo "  Docker: inactive or not installed"
    echo "Ollama service:"
    systemctl is-active ollama &>/dev/null && echo "  Ollama: active" || echo "  Ollama: inactive or not installed"
fi

if command -v ollama &>/dev/null; then
    echo "Ollama ps (timeout 5s):"
    timeout 5 ollama ps 2>/dev/null || echo "Ollama ps timed out or failed (service might be hanging/unresponsive)."
fi

echo ""
echo "Crash check log saved to: $LOG_FILE"

if [[ ${EUID:-$(id -u)} -eq 0 && -n "${SUDO_USER:-}" ]]; then
    chown -R "$SUDO_USER":"$SUDO_USER" "$DIAG_OUT_DIR" 2>/dev/null || true
fi

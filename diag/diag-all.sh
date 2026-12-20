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
export DIAG_OUT_DIR

export TS="${TS:-$(date +"%Y-%m-%d_%H%M")}"
MASTER_LOG="$DIAG_OUT_DIR/${TS}_all_diag.log"

exec > >(tee -a "$MASTER_LOG") 2>&1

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
echo "    MEXOS-SERVER MASTER DIAGNOSTIC SUITE          "
echo "=================================================="
echo "Timestamp: $(date)"
echo "Output Directory: $DIAG_OUT_DIR"
echo "Master Log: $MASTER_LOG"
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

run_subdiag() {
    local name="$1"
    local script="$SCRIPT_DIR/$name"
    echo "=================================================="
    echo "RUNNING: $name"
    echo "=================================================="
    if [ -x "$script" ]; then
        "$script" || echo "WARNING: $name exited with non-zero status."
    else
        echo "ERROR: Script $script not found or not executable."
    fi
    echo ""
}

run_subdiag "crash-check.sh"
run_subdiag "diag-gpu.sh"
run_subdiag "diag-cpu.sh"
run_subdiag "diag-ram.sh"
run_subdiag "diag-disks.sh"

echo "=================================================="
echo "DIAGNOSTIC SUITE COMPLETE"
echo "Master report saved to: $MASTER_LOG"
echo "Individual logs stored in: $DIAG_OUT_DIR"
echo "=================================================="

if [[ ${EUID:-$(id -u)} -eq 0 && -n "${SUDO_USER:-}" ]]; then
    chown -R "$SUDO_USER":"$SUDO_USER" "$DIAG_OUT_DIR" 2>/dev/null || true
fi

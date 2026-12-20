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
LOG_FILE="$DIAG_OUT_DIR/${TS}_disks.log"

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

echo "=== Storage & Disk Diagnostic ==="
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

for cmd in lsblk df mount; do
    if ! command -v "$cmd" &>/dev/null; then
        echo "WARNING: Required command '$cmd' not found."
    fi
done

echo "--- 1. Disk Enumeration (lsblk - physical/block devices) ---"
if command -v lsblk &>/dev/null; then
    lsblk -dno NAME,TYPE,MODEL,SERIAL,ROTA,SIZE | grep -vE 'loop|rom|zram|sr|ram|nbd' || true
else
    echo "lsblk not available."
fi
echo ""

echo "--- 2. SMART Status & Key Attributes ---"
if command -v smartctl &>/dev/null; then
    if [[ "$PRIV_MODE" == "none" ]]; then
        echo "SMART SKIPPED (needs root/sudo): smartctl requires root or passwordless sudo privileges."
    else
        DISK_NAMES=$(lsblk -dno NAME,TYPE | grep -E 'disk' | grep -vE 'zram|loop|sr|ram|nbd' | awk '{print $1}' || true)
        for disk in $DISK_NAMES; do
            dev_path="/dev/$disk"
            echo "Checking disk: $dev_path"
            
            health=$(timeout 3 ${SUDO} smartctl -H "$dev_path" 2>/dev/null | grep -iE 'result|health|test result' || echo "SMART health check failed or disk unresponsive.")
            echo "  Health: $health"
            
            echo "  Key SMART Attributes (IDs 5, 9, 12, 194, 197, 198, 199, 241):"
            timeout 4 ${SUDO} smartctl -A "$dev_path" 2>/dev/null | grep -E '^\s*(5|9|12|194|197|198|199|241)\s' || echo "  (Could not read attributes)"
            echo ""
        done
    fi
else
    echo "smartctl not found (install smartmontools if desired)."
fi
echo ""

echo "--- 3. Filesystem Disk Space (df -h) ---"
if command -v df &>/dev/null; then
    df -h
else
    echo "df not available."
fi
echo ""

echo "--- 4. Active Mount Points ---"
if command -v mount &>/dev/null; then
    mount | grep -E ' / | /mnt| /media| /data' || mount | head -n 20
else
    echo "mount not available."
fi
echo ""

echo "--- 5. LVM Status (pvs, vgs, lvs) ---"
if command -v pvs &>/dev/null; then
    echo "Physical Volumes:"
    pvs 2>/dev/null || echo "pvs failed or no LVM PVs."
else
    echo "pvs not available."
fi

if command -v vgs &>/dev/null; then
    echo "Volume Groups:"
    vgs 2>/dev/null || echo "vgs failed or no LVM VGs."
else
    echo "vgs not available."
fi

if command -v lvs &>/dev/null; then
    echo "Logical Volumes:"
    lvs 2>/dev/null || echo "lvs failed or no LVM LVs."
else
    echo "lvs not available."
fi
echo ""

echo "--- 6. Recent ATA / Storage Errors in dmesg / journalctl ---"
if [[ "$PRIV_MODE" == "none" ]]; then
    echo "SKIPPED (needs root/sudo): dmesg / journalctl -k (kernel logs restricted without root/sudo)."
else
    ATA_ERRS=""
    if command -v dmesg &>/dev/null; then
        ATA_ERRS=$(timeout 3 ${SUDO} dmesg 2>/dev/null | grep -iE 'phyredychg|hard reset|fpdma|ata.*error|buffer I/O error|EXT4-fs error' | tail -n 20 || echo "")
    fi
    if [ -z "$ATA_ERRS" ] && command -v journalctl &>/dev/null; then
        ATA_ERRS=$(timeout 5 ${SUDO} journalctl -k -n 200 --no-pager 2>/dev/null | grep -iE 'phyredychg|hard reset|fpdma|ata.*error|buffer I/O error|EXT4-fs error' | tail -n 20 || echo "")
    fi

    if [ -n "$ATA_ERRS" ]; then
        echo "WARNING: Storage/ATA/filesystem errors found:"
        echo "$ATA_ERRS"
    else
        echo "No recent ATA or disk errors found."
    fi
fi

echo ""
echo "Disks diagnostic log saved to: $LOG_FILE"

if [[ ${EUID:-$(id -u)} -eq 0 && -n "${SUDO_USER:-}" ]]; then
    chown -R "$SUDO_USER":"$SUDO_USER" "$DIAG_OUT_DIR" 2>/dev/null || true
fi

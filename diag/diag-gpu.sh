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
LOG_FILE="$DIAG_OUT_DIR/${TS}_gpu.log"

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

echo "=== GPU Diagnostic (AMD Radeon RX 580) ==="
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

for cmd in lspci sensors ps; do
    if ! command -v "$cmd" &>/dev/null; then
        echo "WARNING: Required command '$cmd' not found."
    fi
done

echo "--- 1. Kernel Module & Driver Binding ---"
if command -v lsmod &>/dev/null; then
    lsmod | grep -E 'amdgpu|radeon' || echo "No amdgpu or radeon kernel modules loaded."
else
    echo "lsmod not available."
fi

if [ -d /sys/class/drm ]; then
    for card_dir in /sys/class/drm/card[0-9]*; do
        if [ -d "$card_dir" ] && [[ "$(basename "$card_dir")" =~ ^card[0-9]+$ ]]; then
            echo "Device uevent for $(basename "$card_dir"):"
            if [ -f "$card_dir/device/uevent" ]; then
                cat "$card_dir/device/uevent" 2>/dev/null || echo "  (Permission denied)"
            fi
            if [ -L "$card_dir/device/driver" ]; then
                echo "  Driver: $(basename "$(readlink "$card_dir/device/driver")")"
            fi
        fi
    done
fi
echo ""

echo "--- 2. PCI / Driver & PCIe Link Status ---"
if command -v lspci &>/dev/null; then
    GPU_PCI=$(lspci -nn | grep -iE 'vga|3d|display' || true)
    echo "$GPU_PCI"
    
    GPU_SLOTS=$(lspci -nn | grep -iE 'vga|3d|display' | cut -d' ' -f1 || true)
    if [[ "$PRIV_MODE" == "none" ]]; then
        echo "SKIPPED (needs root/sudo): lspci -vvv (detailed PCIe link capabilities/status require root/sudo)."
    else
        for slot in $GPU_SLOTS; do
            echo "PCIe Link details for slot $slot:"
            ${SUDO} lspci -s "$slot" -vvv 2>/dev/null | grep -E 'LnkCap|LnkSta' || echo "  (Could not read Lnk details)"
        done
    fi
else
    echo "lspci not available."
fi
echo ""

echo "--- 3. DRM / sysfs GPU Metrics ---"
if [ -d /sys/class/drm ]; then
    FOUND_CARD=0
    for card_dir in /sys/class/drm/card[0-9]*; do
        if [ -d "$card_dir" ] && [[ "$(basename "$card_dir")" =~ ^card[0-9]+$ ]] && [ -d "$card_dir/device" ]; then
            FOUND_CARD=1
            echo "Found card: $(basename "$card_dir")"
            dev="$card_dir/device"
            
            [ -f "$dev/gpu_busy_percent" ] && echo "  GPU Busy %: $(cat "$dev/gpu_busy_percent" 2>/dev/null || echo "N/A")"
            
            if [ -f "$dev/mem_info_vram_used" ]; then
                vram_used_bytes=$(cat "$dev/mem_info_vram_used" 2>/dev/null || echo "0")
                vram_used_human=$(numfmt --to=iec-i --suffix=B < "$dev/mem_info_vram_used" 2>/dev/null || echo "$vram_used_bytes")
                echo "  VRAM Used:  $vram_used_human ($vram_used_bytes bytes)"
            fi
            
            if [ -f "$dev/mem_info_vram_total" ]; then
                vram_total_bytes=$(cat "$dev/mem_info_vram_total" 2>/dev/null || echo "0")
                vram_total_human=$(numfmt --to=iec-i --suffix=B < "$dev/mem_info_vram_total" 2>/dev/null || echo "$vram_total_bytes")
                echo "  VRAM Total: $vram_total_human ($vram_total_bytes bytes)"
            fi
            
            if [ -d "$dev/hwmon" ]; then
                for hw in "$dev"/hwmon/hwmon*; do
                    if [ -d "$hw" ]; then
                        echo "  Hwmon ($(basename "$hw")):"
                        for f in "$hw"/temp*_input "$hw"/fan*_input "$hw"/pwm*; do
                            if [ -f "$f" ]; then
                                val=$(timeout 2 cat "$f" 2>/dev/null || echo "HUNG/NA")
                                if [[ "$val" =~ ^[0-9]+$ ]] && [[ "$f" =~ temp ]]; then
                                    val_c=$(( val / 1000 ))
                                    echo "    $(basename "$f"): ${val_c}°C ($val)"
                                else
                                    echo "    $(basename "$f"): $val"
                                fi
                            fi
                        done
                    fi
                done
            fi
        fi
    done
    [ "$FOUND_CARD" -eq 0 ] && echo "No physical DRM card devices found in /sys/class/drm/"
else
    echo "/sys/class/drm not found."
fi
echo ""

echo "--- 4. Sensors (amdgpu) ---"
if command -v sensors &>/dev/null; then
    timeout 3 sensors 2>/dev/null | grep -A6 -i 'amdgpu' || echo "No amdgpu sensor output or sensors command timed out."
else
    echo "sensors not available."
fi
echo ""

echo "--- 5. Recent Kernel GPU Errors (dmesg / journalctl -k) ---"
if [[ "$PRIV_MODE" == "none" ]]; then
    echo "SKIPPED (needs root/sudo): dmesg / journalctl -k (kernel logs restricted without root/sudo)."
else
    DMESG_GPU=""
    if command -v dmesg &>/dev/null; then
        DMESG_GPU=$(timeout 3 ${SUDO} dmesg 2>/dev/null | grep -iE 'amdgpu|ring|timeout|gpu reset|atombios|-110|-22' | tail -n 25 || echo "")
    fi
    if [ -z "$DMESG_GPU" ] && command -v journalctl &>/dev/null; then
        echo "dmesg empty/restricted, falling back to journalctl -k..."
        DMESG_GPU=$(timeout 5 ${SUDO} journalctl -k -n 200 --no-pager 2>/dev/null | grep -iE 'amdgpu|ring|timeout|gpu reset|atombios|-110|-22' | tail -n 25 || echo "")
    fi

    if [ -n "$DMESG_GPU" ]; then
        echo "$DMESG_GPU"
    else
        echo "No recent amdgpu kernel errors found."
    fi
fi
echo ""

echo "--- 6. Ollama / Llama Processes & D-State Check ---"
if command -v ps &>/dev/null; then
    echo "Active llama / ollama processes:"
    ps -eo pid,stat,%cpu,%mem,comm,args | grep -iE 'ollama|llama' | grep -v grep || echo "No running ollama/llama processes found."
    
    echo "Checking for any D-state processes related to GPU / Ollama:"
    ps -eo pid,stat,cmd | awk '$2 ~ /D/ {print}'
else
    echo "ps not available."
fi

echo ""
echo "GPU diagnostic log saved to: $LOG_FILE"

if [[ ${EUID:-$(id -u)} -eq 0 && -n "${SUDO_USER:-}" ]]; then
    chown -R "$SUDO_USER":"$SUDO_USER" "$DIAG_OUT_DIR" 2>/dev/null || true
fi

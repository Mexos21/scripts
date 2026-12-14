#!/usr/bin/env bash
# sysmonitor.sh - Live CPU / GPU(s) / RAM usage and temps
# Supports: interactive arrow-key mode selection, 5 view modes, custom thresholds, multi-GPU support, and alerts.
# Requires: lm-sensors, bc

set -uo pipefail

# ---------- Colors & Theme ----------
C_RESET="\033[0m"
C_BOLD="\033[1m"
C_DIM="\033[2m"
C_GREEN="\033[32m"
C_YELLOW="\033[33m"
C_RED="\033[31m"
C_CYAN="\033[36m"
C_MAGENTA="\033[35m"

INTERVAL="${SYSMON_INTERVAL:-1}"
WINDOW="${SYSMON_WINDOW:-300}"

# ---------- Custom Thresholds (via Env or Defaults) ----------
CPU_WARN="${SYSMON_CPU_WARN:-70}"
CPU_CRIT="${SYSMON_CPU_CRIT:-85}"
GPU_WARN="${SYSMON_GPU_WARN:-70}"
GPU_CRIT="${SYSMON_GPU_CRIT:-90}"
RAM_WARN="${SYSMON_RAM_WARN:-75}"
RAM_CRIT="${SYSMON_RAM_CRIT:-90}"

# ---------- Interactive Arrow-Key Mode Selection ----------
select_mode_interactive() {
    local options=(
        "default  - Full detailed view"
        "compact  - Clean multi-line ticker (all GPUs)"
        "table    - Perfectly aligned grid"
        "silent   - Critical alerts only (with status)"
        "minimal  - Single-line summary (all GPUs)"
    )
    local modes=("default" "compact" "table" "silent" "minimal")
    local current=0
    local num_options=${#options[@]}

    tput civis 2>/dev/null || true

    print_menu() {
        local redraw=$1
        if (( redraw > 0 )); then
            printf "\033[%dA" $((num_options + 2))
        fi
        printf "%b=== System Monitor Mode Selection (10s timeout) ===%b\n" "$C_BOLD$C_CYAN" "$C_RESET"
        for i in "${!options[@]}"; do
            if (( i == current )); then
                printf "  %b> %s%b\n" "$C_GREEN$C_BOLD" "${options[i]}" "$C_RESET"
            else
                printf "    %s\n" "${options[i]}"
            fi
        done
        printf "%bUse Up/Down arrows to select, Enter to confirm (or press 1-5).%b\n" "$C_DIM" "$C_RESET"
    }

    print_menu 0
    local start_time=$(date +%s)
    
    while true; do
        local elapsed=$(( $(date +%s) - start_time ))
        local remaining=$(( 10 - elapsed ))
        if (( remaining <= 0 )); then
            tput cnorm 2>/dev/null || true
            echo -e "\nTimeout reached. Auto-selecting 'default' mode."
            MODE="default"
            return
        fi

        local char
        if ! IFS= read -t 1 -rsn1 char; then
            continue
        fi

        if [[ "$char" == $'\033' ]]; then
            local seq
            read -t 0.1 -rsn2 seq
            if [[ "$seq" == "[A" ]]; then
                ((current--))
                ((current < 0)) && current=$((num_options - 1))
                print_menu 1
            elif [[ "$seq" == "[B" ]]; then
                ((current++))
                ((current >= num_options)) && current=0
                print_menu 1
            fi
        elif [[ -z "$char" ]]; then
            break
        elif [[ "$char" =~ [1-5] ]]; then
            current=$((char - 1))
            break
        fi
    done

    tput cnorm 2>/dev/null || true
    MODE="${modes[current]}"
}

if [[ -z "${SYSMON_MODE:-}" && -t 0 ]]; then
    select_mode_interactive
else
    MODE="${SYSMON_MODE:-default}"
fi

case "$MODE" in
    default|compact|table|silent|minimal) ;;
    *) MODE="default";;
esac

# ---------- Temp History & Max Tracking (File-backed Ring Buffers) ----------
HIST_DIR=$(mktemp -d)
trap 'rm -rf "$HIST_DIR"' EXIT

record_temp() {
    local key="$1"
    local temp="$2"
    [[ -z "$temp" || "$temp" == "N/A" ]] && return
    [[ "$temp" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return
    temp=${temp%.*}

    local max_file="$HIST_DIR/max_$key"
    local prev=0
    [[ -r "$max_file" ]] && prev=$(<"$max_file")
    (( temp > prev )) && echo "$temp" > "$max_file"

    printf "%s %s\n" "$(date +%s)" "$temp" >> "$HIST_DIR/$key"
}

prune_and_max() {
    local key="$1"
    local file="$HIST_DIR/$key"
    local max_file="$HIST_DIR/max_$key"
    local all_time="N/A"
    [[ -r "$max_file" ]] && all_time=$(<"$max_file")

    [[ ! -s "$file" ]] && { printf "%s %s\n" "N/A" "$all_time"; return; }

    local cutoff=$(( $(date +%s) - WINDOW ))
    local rolling
    rolling=$(awk -v c="$cutoff" '$1 >= c { if ($2+0 > m) m = $2+0 } END { if (m == 0) print "N/A"; else print m }' "$file")
    awk -v c="$cutoff" '$1 >= c' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
    printf "%s %s\n" "$rolling" "$all_time"
}

# ---------- Helpers ----------
colorize() {
    local v="${1:-0}"
    local warn="${2:-70}"
    local crit="${3:-90}"
    [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]] || v=0
    if (( $(echo "$v >= $crit" | bc -l) )); then
        printf "%b" "$C_RED"
    elif (( $(echo "$v >= $warn" | bc -l) )); then
        printf "%b" "$C_YELLOW"
    else
        printf "%b" "$C_GREEN"
    fi
}

bar() {
    local pct="$1"
    local width="${2:-20}"
    [[ "$pct" =~ ^[0-9]+$ ]] || pct=0
    local filled=$(( pct * width / 100 ))
    local empty=$(( width - filled ))
    printf "["
    colorize "$pct"
    for ((i=0;i<filled;i++)); do printf "█"; done
    printf "%b" "$C_RESET"
    for ((i=0;i<empty;i++)); do printf "░"; done
    printf "]"
}

show_alert() {
    local component="$1"
    local temp="$2"
    local threshold="$3"
    [[ -z "$temp" || "$temp" == "N/A" ]] && return
    [[ "$temp" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return
    if (( $(echo "$temp >= $threshold" | bc -l) )); then
        local alert_msg="[CRITICAL ALERT] $component temperature is ${temp}°C (threshold: ${threshold}°C) at $(date '+%Y-%m-%d %H:%M:%S')"
        printf "%b%b\n" "$C_RED" "$alert_msg" >&2
        command -v logger >/dev/null 2>&1 && logger -p user.crit "$alert_msg"
    fi
}

# ---------- Data Collection ----------
read_cpu_stat() {
    awk '/^cpu / {for(i=2;i<=NF;i++) printf "%s ", $i; print ""}' /proc/stat
}

get_cpu_usage() {
    local -a s1 s2
    read -ra s1 <<< "$(read_cpu_stat)" || true
    sleep 0.2
    read -ra s2 <<< "$(read_cpu_stat)" || true

    local idle1=$((s1[3] + s1[4]))
    local idle2=$((s2[3] + s2[4]))
    local total1=0 total2=0
    for v in "${s1[@]}"; do total1=$((total1 + v)); done
    for v in "${s2[@]}"; do total2=$((total2 + v)); done

    local dt=$((total2 - total1))
    local di=$((idle2 - idle1))
    (( dt == 0 )) && { echo "0.0"; return; }
    awk -v dt="$dt" -v di="$di" 'BEGIN { printf "%.1f", (1 - di/dt) * 100 }'
}

get_cpu_temp() {
    sensors 2>/dev/null | awk '/^(Package id 0|Tctl|Tdie|CPU Temperature|Core 0|Physical id 0):/ {
        for (i=1;i<=NF;i++) if ($i ~ /^\+[0-9]/) { gsub(/[+°C]/,"",$i); printf "%d", $i; exit }
    }' | head -n1
}

get_cpu_freq() {
    [[ -r /proc/cpuinfo ]] && awk -F: '/cpu MHz/ {sum+=$2; n++} END { if (n>0) printf "%.2f", sum/n/1000 }' /proc/cpuinfo
}

get_ram() {
    awk '/MemTotal:/ { total=$2 } /MemAvailable:/ { avail=$2 } END {
        used = total - avail
        printf "%.1f %.1f %.1f %.1f\n", used/1024/1024, total/1024/1024, (used/total)*100, avail/1024/1024
    }' /proc/meminfo
}

gpu_nvidia_data() {
    nvidia-smi --query-gpu=utilization.gpu,temperature.gpu,memory.used,memory.total,name \
               --format=csv,noheader,nounits 2>/dev/null | head -n1
}

gpu_amd_data() {
    local results=()
    local d
    for d in /sys/class/drm/card*/device; do
        [[ -r "$d/gpu_busy_percent" ]] || continue
        local busy=$(<"$d/gpu_busy_percent") temp="N/A"
        for h in "$d"/hwmon/hwmon*; do
            [[ -r "$h/temp1_input" ]] && { temp=$(( $(<"$h/temp1_input") / 1000 )); break; }
        done
        local used="N/A" total="N/A"
        [[ -r "$d/mem_info_vram_used"  ]] && used=$((  $(<"$d/mem_info_vram_used")  / 1024 / 1024 ))
        [[ -r "$d/mem_info_vram_total" ]] && total=$(( $(<"$d/mem_info_vram_total") / 1024 / 1024 ))
        local name=$(grep -m1 -i '^DRIVER=' "$d/uevent" 2>/dev/null | cut -d= -f2)
        results+=("$busy|$temp|$used|$total|${name:-amdgpu}")
    done

    if (( ${#results[@]} > 0 )); then
        printf "%s\n" "${results[@]}"
        return
    fi

    if command -v rocm-smi >/dev/null 2>&1; then
        local u=$(rocm-smi --showuse 2>/dev/null | awk '/GPU use/ {gsub(/%/,"",$NF); print $NF; exit}')
        local t=$(rocm-smi --showtemp 2>/dev/null | awk '/edge/ {gsub(/c/,"",$NF); print $NF; exit}')
        printf "%s|%s|N/A|N/A|rocm-smi\n" "${u:-N/A}" "${t:-N/A}"
        return
    fi
}

gpu_intel_data() {
    local d
    for d in /sys/class/drm/card*/device; do
        [[ -r "$d/uevent" ]] || continue
        if grep -qi "DRIVER=i915\|DRIVER=xe" "$d/uevent" 2>/dev/null; then
            local temp="N/A"
            for h in "$d"/hwmon/hwmon*; do
                [[ -r "$h/temp1_input" ]] && { temp=$(( $(<"$h/temp1_input") / 1000 )); break; }
            done
            local freq="N/A"
            [[ -r "$d/gt_cur_freq_mhz" ]] && freq=$(<"$d/gt_cur_freq_mhz")
            printf "N/A|%s|N/A|N/A|Intel iGPU (%s MHz)\n" "$temp" "$freq"
            return
        fi
    done
}

GPU_NVIDIA=0
GPU_AMD=0
GPU_INTEL=0

detect_gpus() {
    command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1 && GPU_NVIDIA=1
    compgen -G "/sys/class/drm/card*/device/gpu_busy_percent" >/dev/null 2>&1 && GPU_AMD=1 || \
        { command -v rocm-smi >/dev/null 2>&1 && rocm-smi -i >/dev/null 2>&1 && GPU_AMD=1; }
    for d in /sys/class/drm/card*/device; do
        if [[ -r "$d/uevent" ]] && grep -qi "DRIVER=i915\|DRIVER=xe" "$d/uevent" 2>/dev/null; then
            GPU_INTEL=1
            break
        fi
    done
}

declare SYS_CPU_USAGE SYS_CPU_TEMP SYS_CPU_FREQ SYS_RAM SYS_NVIDIA SYS_AMD SYS_INTEL

collect_data() {
    local tmp=$(mktemp -d) || return
    get_cpu_usage > "$tmp/cpu_usage" &
    get_cpu_temp  > "$tmp/cpu_temp"  &
    get_cpu_freq  > "$tmp/cpu_freq"  &
    get_ram       > "$tmp/ram"       &
    (( GPU_NVIDIA )) && gpu_nvidia_data > "$tmp/nvidia" &
    (( GPU_AMD ))    && gpu_amd_data    > "$tmp/amd"    &
    (( GPU_INTEL ))  && gpu_intel_data  > "$tmp/intel"  &
    wait

    SYS_CPU_USAGE=$(<"$tmp/cpu_usage")
    SYS_CPU_TEMP=$(<"$tmp/cpu_temp")
    SYS_CPU_FREQ=$(<"$tmp/cpu_freq")
    SYS_RAM=$(<"$tmp/ram")
    (( GPU_NVIDIA )) && SYS_NVIDIA=$(<"$tmp/nvidia")
    (( GPU_AMD ))    && SYS_AMD=$(<"$tmp/amd")
    (( GPU_INTEL ))  && SYS_INTEL=$(<"$tmp/intel")
    rm -rf "$tmp"

    record_temp cpu "$SYS_CPU_TEMP"
    if (( GPU_NVIDIA )) && [[ -n "${SYS_NVIDIA:-}" ]]; then
        record_temp nvidia "$(echo "$SYS_NVIDIA" | awk -F, '{gsub(/ /,"",$2); print $2}')"
    fi
    if (( GPU_AMD )) && [[ -n "${SYS_AMD:-}" ]]; then
        while IFS='|' read -r _ atemp _ _ _; do
            record_temp amd "$atemp"
        done <<< "${SYS_AMD:-}"
    fi
    if (( GPU_INTEL )) && [[ -n "${SYS_INTEL:-}" ]]; then
        while IFS='|' read -r _ itemp _ _ _; do
            record_temp intel "$itemp"
        done <<< "${SYS_INTEL:-}"
    fi
}

get_all_gpus_summary() {
    local summaries=()
    if (( GPU_NVIDIA )) && [[ -n "${SYS_NVIDIA:-}" ]]; then
        local guse gtemp; IFS=',' read -r guse gtemp _ _ _ <<< "$SYS_NVIDIA" || true
        summaries+=("NVIDIA $(echo "$guse" | xargs)% ($(echo "$gtemp" | xargs)°C)")
    fi
    if (( GPU_AMD )) && [[ -n "${SYS_AMD:-}" ]]; then
        while IFS='|' read -r abusy atemp _ _ _; do
            [[ -z "$abusy" ]] && continue
            summaries+=("AMD ${abusy}% (${atemp}°C)")
        done <<< "${SYS_AMD:-}"
    fi
    if (( GPU_INTEL )) && [[ -n "${SYS_INTEL:-}" ]]; then
        while IFS='|' read -r _ itemp _ _ iname; do
            [[ -z "$iname" ]] && continue
            summaries+=("Intel (${itemp}°C)")
        done <<< "${SYS_INTEL:-}"
    fi
    if (( ${#summaries[@]} == 0 )); then
        echo "N/A"
    else
        local IFS=", "
        echo "${summaries[*]}"
    fi
}

# ---------- Rendering Functions ----------
render_cpu() {
    local cpu_rolling cpu_max
    read -r cpu_rolling cpu_max < <(prune_and_max cpu)

    printf "%b\n" "${C_BOLD}${C_MAGENTA}▸ CPU${C_RESET}"
    printf "  Usage:  %s %b%5s%%%b\n" "$(bar "${SYS_CPU_USAGE%.*}")" "$(colorize "$SYS_CPU_USAGE" "$CPU_WARN" "$CPU_CRIT")" "$SYS_CPU_USAGE" "$C_RESET"
    [[ -n "$SYS_CPU_FREQ" ]] && printf "  Freq:   %s GHz\n" "$SYS_CPU_FREQ"
    if [[ -n "$SYS_CPU_TEMP" ]]; then
        printf "  Temp:   %b%s°C%b  %b(5m max: %s°C | all-time max: %s°C)%b\n" \
            "$(colorize "$SYS_CPU_TEMP" "$CPU_WARN" "$CPU_CRIT")" "$SYS_CPU_TEMP" "$C_RESET" "$C_DIM" "$cpu_rolling" "$cpu_max" "$C_RESET"
    else
        printf "  Temp:   %s\n" "N/A (run sudo sensors-detect)"
    fi
}

render_ram() {
    local used total pct avail
    read -r used total pct avail <<< "$SYS_RAM" || true
    printf "%b\n" "${C_BOLD}${C_MAGENTA}▸ RAM${C_RESET}"
    if [[ -n "${pct:-}" ]]; then
        printf "  Usage:  %s %b%5s%%%b\n" "$(bar "${pct%.*}")" "$(colorize "$pct" "$RAM_WARN" "$RAM_CRIT")" "$pct" "$C_RESET"
        printf "  Used:   %s GiB / %s GiB\n  Free:   %s GiB\n" "$used" "$total" "$avail"
    else
        printf "  %s\n" "N/A"
    fi
}

render_gpu() {
    (( GPU_NVIDIA || GPU_AMD || GPU_INTEL )) && printf "%b\n" "${C_BOLD}${C_MAGENTA}▸ GPU${C_RESET}"

    if (( GPU_NVIDIA )) && [[ -n "${SYS_NVIDIA:-}" ]]; then
        local guse gtemp gmem_used gmem_total gname
        IFS=',' read -r guse gtemp gmem_used gmem_total gname <<< "$SYS_NVIDIA" || true
        guse=$(echo "$guse" | xargs); gtemp=$(echo "$gtemp" | xargs)
        local n_rolling n_max
        read -r n_rolling n_max < <(prune_and_max nvidia)
        printf "  %bNVIDIA%b  %s\n" "$C_BOLD" "$C_RESET" "$(echo "$gname" | xargs)"
        printf "    Usage:  %s %b%5s%%%b\n" "$(bar "$guse")" "$(colorize "$guse" "$GPU_WARN" "$GPU_CRIT")" "$guse" "$C_RESET"
        printf "    Temp:   %b%s°C%b  %b(5m max: %s°C | all-time max: %s°C)%b\n" \
            "$(colorize "$gtemp" "$GPU_WARN" "$GPU_CRIT")" "$gtemp" "$C_RESET" "$C_DIM" "$n_rolling" "$n_max" "$C_RESET"
        printf "    VRAM:   %s MiB / %s MiB\n" "$(echo "$gmem_used" | xargs)" "$(echo "$gmem_total" | xargs)"
    fi

    if (( GPU_AMD )) && [[ -n "${SYS_AMD:-}" ]]; then
        while IFS='|' read -r abusy atemp aused atotal aname; do
            [[ -z "$abusy" ]] && continue
            local a_rolling a_max
            read -r a_rolling a_max < <(prune_and_max amd)
            printf "  %bAMD%b  %s\n" "$C_BOLD" "$C_RESET" "${aname:-amdgpu}"
            [[ "$abusy" != "N/A" && -n "$abusy" ]] && \
                printf "    Usage:  %s %b%5s%%%b\n" "$(bar "$abusy")" "$(colorize "$abusy" "$GPU_WARN" "$GPU_CRIT")" "$abusy" "$C_RESET"
            [[ "$atemp" != "N/A" && -n "$atemp" ]] && \
                printf "    Temp:   %b%s°C%b  %b(5m max: %s°C | all-time max: %s°C)%b\n" \
                    "$(colorize "$atemp" "$GPU_WARN" "$GPU_CRIT")" "$atemp" "$C_RESET" "$C_DIM" "$a_rolling" "$a_max" "$C_RESET"
            [[ "$aused" != "N/A" && "$atotal" != "N/A" ]] && \
                printf "    VRAM:   %s MiB / %s MiB\n" "$aused" "$atotal"
        done <<< "${SYS_AMD:-}"
    fi

    if (( GPU_INTEL )) && [[ -n "${SYS_INTEL:-}" ]]; then
        while IFS='|' read -r _ itemp _ _ iname; do
            [[ -z "$iname" ]] && continue
            printf "  %bIntel%b  %s\n" "$C_BOLD" "$C_RESET" "$iname"
            [[ "$itemp" != "N/A" && -n "$itemp" ]] && \
                printf "    Temp:   %b%s°C%b\n" "$(colorize "$itemp" "$GPU_WARN" "$GPU_CRIT")" "$itemp" "$C_RESET"
        done <<< "${SYS_INTEL:-}"
    fi

    (( !GPU_NVIDIA && !GPU_AMD && !GPU_INTEL )) && printf "  %s\n" "No GPU tool detected"
}

render_default() {
    printf "%b\n" "${C_BOLD}${C_CYAN}════════════════ System Monitor ════════════════${C_RESET}"
    printf "%b\n\n" "${C_DIM}$(date '+%Y-%m-%d %H:%M:%S') • Thresholds [CPU: ${CPU_WARN}/${CPU_CRIT}°C, GPU: ${GPU_WARN}/${GPU_CRIT}°C]%b\n" "${C_RESET}"
    render_cpu; printf "\n"; render_ram; printf "\n"; render_gpu
    printf "\n%b\n" "${C_DIM}Window: ${WINDOW}s  •  Press Ctrl+C to exit${C_RESET}"
}

render_compact() {
    local cpu_t="${SYS_CPU_TEMP:-N/A}°C"
    local used total pct avail; read -r used total pct avail <<< "$SYS_RAM" || true
    local ram_pct="${pct:-N/A}%"
    local gpu_summary=$(get_all_gpus_summary)

    printf "%b[%s]%b\n" "$C_CYAN" "$(date '+%Y-%m-%d %H:%M:%S')" "$C_RESET"
    printf "  CPU:  %b%5.1f%%%b (%s) %s\n" "$(colorize "${SYS_CPU_USAGE:-0}" "$CPU_WARN" "$CPU_CRIT")" "${SYS_CPU_USAGE:-0}" "$C_RESET" "$cpu_t" "$(bar "${SYS_CPU_USAGE%.*}" 15)"
    printf "  RAM:  %b%5.1f%%%b (%s/%s GiB) %s\n" "$(colorize "${pct:-0}" "$RAM_WARN" "$RAM_CRIT")" "${pct:-0}" "$C_RESET" "$used" "$total" "$(bar "${pct%.*}" 15)"
    printf "  GPU:  %s\n" "$gpu_summary"
}

render_table() {
    local cpu_rolling cpu_max; read -r cpu_rolling cpu_max < <(prune_and_max cpu)
    local used total pct avail; read -r used total pct avail <<< "$SYS_RAM" || true

    printf "%b\n" "${C_BOLD}${C_CYAN}════════════════ System Monitor (Table: $(date '+%Y-%m-%d %H:%M:%S')) ════════════════${C_RESET}"
    printf "%b\n" "${C_BOLD}${C_CYAN}┌──────────┬────────┬─────────┬──────────────────────────────────────────┐${C_RESET}"
    printf "%b\n" "${C_BOLD}${C_CYAN}│ Comp     │ Usage  │ Temp    │ Details                                  │${C_RESET}"
    printf "%b\n" "${C_BOLD}${C_CYAN}├──────────┼────────┼─────────┼──────────────────────────────────────────┤${C_RESET}"
    
    # CPU row (plain text formatting first, color wrapped outside for 100% alignment)
    local cpu_u_txt=$(printf "%5.1f%%" "${SYS_CPU_USAGE:-0}")
    local cpu_t_txt=$(printf "%3s°C" "${SYS_CPU_TEMP:-N/A}")
    printf "│ %-8s │ %b%s%b │ %b%s%b   │ Freq: %-6s GHz (5m max: %s°C)       │\n" \
        "CPU" \
        "$(colorize "${SYS_CPU_USAGE:-0}" "$CPU_WARN" "$CPU_CRIT")" "$cpu_u_txt" "$C_RESET" \
        "$(colorize "${SYS_CPU_TEMP:-0}" "$CPU_WARN" "$CPU_CRIT")" "$cpu_t_txt" "$C_RESET" \
        "${SYS_CPU_FREQ:-N/A}" "$cpu_rolling"

    # RAM row
    local ram_u_txt=$(printf "%5.1f%%" "${pct:-0}")
    printf "│ %-8s │ %b%s%b │ %-7s │ Used: %s / %s GiB                 │\n" \
        "RAM" \
        "$(colorize "${pct:-0}" "$RAM_WARN" "$RAM_CRIT")" "$ram_u_txt" "$C_RESET" \
        "N/A" "$used" "$total"

    # GPU rows
    if (( GPU_NVIDIA )) && [[ -n "${SYS_NVIDIA:-}" ]]; then
        local guse gtemp gmem_used gmem_total; IFS=',' read -r guse gtemp gmem_used gmem_total _ <<< "$SYS_NVIDIA" || true
        guse=$(echo "$guse" | xargs); gtemp=$(echo "$gtemp" | xargs)
        local n_u_txt=$(printf "%5s%%" "$guse")
        local n_t_txt=$(printf "%3s°C" "$gtemp")
        printf "│ %-8s │ %b%s%b │ %b%s%b   │ VRAM: %s / %s MiB               │\n" \
            "NVIDIA" \
            "$(colorize "$guse" "$GPU_WARN" "$GPU_CRIT")" "$n_u_txt" "$C_RESET" \
            "$(colorize "$gtemp" "$GPU_WARN" "$GPU_CRIT")" "$n_t_txt" "$C_RESET" \
            "$(echo "$gmem_used" | xargs)" "$(echo "$gmem_total" | xargs)"
    fi

    if (( GPU_AMD )) && [[ -n "${SYS_AMD:-}" ]]; then
        while IFS='|' read -r abusy atemp aused atotal aname; do
            [[ -z "$abusy" ]] && continue
            local a_u_txt=$(printf "%5s%%" "$abusy")
            local a_t_txt=$(printf "%3s°C" "$atemp")
            printf "│ %-8s │ %b%s%b │ %b%s%b   │ VRAM: %s / %s MiB               │\n" \
                "AMD GPU" \
                "$(colorize "$abusy" "$GPU_WARN" "$GPU_CRIT")" "$a_u_txt" "$C_RESET" \
                "$(colorize "$atemp" "$GPU_WARN" "$GPU_CRIT")" "$a_t_txt" "$C_RESET" \
                "${aused:-N/A}" "${atotal:-N/A}"
        done <<< "${SYS_AMD:-}"
    fi

    if (( GPU_INTEL )) && [[ -n "${SYS_INTEL:-}" ]]; then
        while IFS='|' read -r _ itemp _ _ iname; do
            [[ -z "$iname" ]] && continue
            local i_t_txt=$(printf "%3s°C" "$itemp")
            printf "│ %-8s │ %-6s │ %b%s%b   │ %-40s │\n" \
                "Intel" "N/A" \
                "$(colorize "$itemp" "$GPU_WARN" "$GPU_CRIT")" "$i_t_txt" "$C_RESET" \
                "$iname"
        done <<< "${SYS_INTEL:-}"
    fi

    printf "%b\n" "${C_BOLD}${C_CYAN}└──────────┴────────┴─────────┴──────────────────────────────────────────┘${C_RESET}"
}

render_silent() {
    printf "%b[%s]%b %b[Silent Mode Active]%b Monitoring system for critical alerts (CPU >= %s°C, GPU >= %s°C)... Press Ctrl+C to exit.\n" \
        "$C_CYAN" "$(date '+%Y-%m-%d %H:%M:%S')" "$C_RESET" \
        "$C_BOLD$C_YELLOW" "$C_RESET" "$CPU_CRIT" "$GPU_CRIT"
}

render_minimal() {
    local cpu_t="${SYS_CPU_TEMP:-N/A}°C" ram_pct="N/A"
    local used total pct avail; read -r used total pct avail <<< "$SYS_RAM" || true
    [[ -n "${pct:-}" ]] && ram_pct="${pct}%"
    local gpu_summary=$(get_all_gpus_summary)

    printf "[%s] CPU: %s%% (%s) | GPU: %s | RAM: %s (%sGiB)\n" \
        "$(date '+%H:%M:%S')" "${SYS_CPU_USAGE:-0}" "$cpu_t" "$gpu_summary" "$ram_pct" "$used"
}

# ---------- Execution Flow ----------
run_once() {
    collect_data
    [[ -n "${SYS_CPU_TEMP:-}" ]] && show_alert "CPU" "$SYS_CPU_TEMP" "$CPU_CRIT"
    if (( GPU_NVIDIA )) && [[ -n "${SYS_NVIDIA:-}" ]]; then
        show_alert "NVIDIA GPU" "$(echo "$SYS_NVIDIA" | awk -F, '{gsub(/ /,"",$2); print $2}')" "$GPU_CRIT"
    fi
    if (( GPU_AMD )) && [[ -n "${SYS_AMD:-}" ]]; then
        while IFS='|' read -r _ atemp _ _ _; do
            show_alert "AMD GPU" "$atemp" "$GPU_CRIT"
        done <<< "${SYS_AMD:-}"
    fi
    if (( GPU_INTEL )) && [[ -n "${SYS_INTEL:-}" ]]; then
        while IFS='|' read -r _ itemp _ _ _; do
            show_alert "Intel GPU" "$itemp" "$GPU_CRIT"
        done <<< "${SYS_INTEL:-}"
    fi

    case "$MODE" in
        default) render_default ;;
        compact) render_compact ;;
        table)   render_table ;;
        silent)  render_silent ;;
        minimal) render_minimal ;;
        *)       render_default ;;
    esac
}

run_interval_handler() {
    local start=$(date +%s.%N)
    run_once
    local end=$(date +%s.%N)
    local tosleep
    tosleep=$(awk -v s="$start" -v e="$end" -v i="$INTERVAL" 'BEGIN { t = i - (e - s); if (t < 0) t = 0; printf "%.3f", t }')
    sleep "$tosleep"
}

# ---------- Main ----------
command -v sensors >/dev/null 2>&1 || echo "Warning: 'sensors' (lm-sensors) not found." >&2
command -v bc >/dev/null 2>&1 || { echo "Error: 'bc' is required." >&2; exit 1; }

detect_gpus

if [[ ! -t 1 ]]; then
    run_once
    exit 0
fi

cleanup() {
    printf "%b\n" "$C_RESET"
    tput cnorm 2>/dev/null || true
    exit 0
}
trap cleanup INT TERM EXIT

tput civis 2>/dev/null || true
printf '\033[2J'

while true; do
    printf '\033[H'
    run_interval_handler
    printf '\033[J'
done

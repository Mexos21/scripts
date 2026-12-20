#!/usr/bin/env bash
# sysmonitor.sh - Live CPU / GPU(s) / RAM usage and temps
# Supports: interactive arrow-key mode selection, 5 view modes, custom thresholds,
#           multi-GPU support, alerts, -o flag, and live 'o' toggle for `ollama ps`.
# Requires: lm-sensors, bc (optional: ollama)

set -uo pipefail
export LC_NUMERIC=C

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

# ---------- Component Visibility Flags ----------
SHOW_CPU="${SYSMON_CPU:-1}"
SHOW_RAM="${SYSMON_RAM:-1}"
SHOW_GPU="${SYSMON_GPU:-1}"
SHOW_DISKS="${SYSMON_DISKS:-0}"
SHOW_OLLAMA="${SYSMON_OLLAMA:-0}"

# ---------- Custom Thresholds (via Env or Defaults) ----------
CPU_WARN="${SYSMON_CPU_WARN:-70}"
CPU_CRIT="${SYSMON_CPU_CRIT:-85}"
GPU_WARN="${SYSMON_GPU_WARN:-70}"
GPU_CRIT="${SYSMON_GPU_CRIT:-90}"
RAM_WARN="${SYSMON_RAM_WARN:-75}"
RAM_CRIT="${SYSMON_RAM_CRIT:-90}"
DISK_WARN="${SYSMON_DISK_WARN:-75}"
DISK_CRIT="${SYSMON_DISK_CRIT:-90}"

CLI_MODE=""
SAVED_STTY=""

usage() {
    cat <<EOF
Uso: $(basename "$0") [-o] [-d] [-m modo] [-i seg] [-w seg] [-h]

Opciones:
  -o          Muestra la salida de 'ollama ps' al iniciar
  -d          Muestra la información de discos duros al iniciar
  -m MODO     Modo inicial: default | compact | table | silent | minimal
  -i SEG      Intervalo de refresco en segundos (por defecto: ${INTERVAL})
  -w SEG      Ventana de historial en segundos (por defecto: ${WINDOW})
  -h          Muestra esta ayuda

Durante la ejecución interactiva:
  c / C       Muestra u oculta CPU
  r / R       Muestra u oculta RAM
  g / G       Muestra u oculta GPU
  d / D       Muestra u oculta Discos Duros (Espacio e I/O)
  o / O       Muestra u oculta 'ollama ps'
  Ctrl+C      Salir
EOF
}

while getopts ":om:i:w:hd" opt; do
    case "$opt" in
        o) SHOW_OLLAMA=1 ;;
        d) SHOW_DISKS=1 ;;
        m) CLI_MODE="$OPTARG" ;;
        i) INTERVAL="$OPTARG" ;;
        w) WINDOW="$OPTARG" ;;
        h) usage; exit 0 ;;
        \?) echo "Opción inválida: -$OPTARG" >&2; usage; exit 1 ;;
        :)  echo "La opción -$OPTARG requiere un argumento." >&2; usage; exit 1 ;;
    esac
done
shift $((OPTIND - 1))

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

if [[ -n "$CLI_MODE" ]]; then
    MODE="$CLI_MODE"
elif [[ -n "${SYSMON_MODE:-}" ]]; then
    MODE="$SYSMON_MODE"
elif [[ -t 0 ]]; then
    select_mode_interactive
else
    MODE="default"
fi

case "$MODE" in
    default|compact|table|silent|minimal) ;;
    *) MODE="default" ;;
esac

# ---------- Temp History & Max Tracking (File-backed Ring Buffers) ----------
HIST_DIR=$(mktemp -d)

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
    if (( $(echo "$v >= $crit" | bc -l 2>/dev/null || echo 0) )); then
        printf "%b" "$C_RED"
    elif (( $(echo "$v >= $warn" | bc -l 2>/dev/null || echo 0) )); then
        printf "%b" "$C_YELLOW"
    else
        printf "%b" "$C_GREEN"
    fi
}

bar() {
    local pct="$1"
    local width="${2:-20}"
    local warn="${3:-70}"
    local crit="${4:-90}"
    [[ "$pct" =~ ^[0-9]+$ ]] || pct=0
    (( pct < 0 )) && pct=0
    (( pct > 100 )) && pct=100
    local filled=$(( pct * width / 100 ))
    local empty=$(( width - filled ))
    printf "["
    colorize "$pct" "$warn" "$crit"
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
    if (( $(echo "$temp >= $threshold" | bc -l 2>/dev/null || echo 0) )); then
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
    local freq_sum=0 freq_count=0 f
    for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq; do
        if [[ -r "$f" ]]; then
            local val
            val=$(<"$f")
            if [[ "$val" =~ ^[0-9]+$ ]]; then
                freq_sum=$((freq_sum + val))
                ((freq_count++))
            fi
        fi
    done
    if (( freq_count > 0 )); then
        awk -v s="$freq_sum" -v n="$freq_count" 'BEGIN { printf "%.2f", (s / n) / 1000000 }'
        return
    fi
    [[ -r /proc/cpuinfo ]] && awk -F: '/cpu MHz/ {sum+=$2; n++} END { if (n>0) printf "%.2f", sum/n/1000 }' /proc/cpuinfo
}

get_ram() {
    awk '
    /MemTotal:/ { total = $2 }
    /MemAvailable:/ { avail = $2 }
    /MemFree:/ { free = $2 }
    /Buffers:/ { buffers = $2 }
    /^Cached:/ { cached = $2 }
    END {
        if (avail == "" || avail == 0) {
            avail = free + buffers + cached
        }
        used = total - avail
        if (total > 0) {
            pct = (used / total) * 100
        } else {
            pct = 0
        }
        printf "%.1f %.1f %.1f %.1f\n", used/1024/1024, total/1024/1024, pct, avail/1024/1024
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

get_ollama_ps() {
    if ! command -v ollama >/dev/null 2>&1; then
        printf "%bollama no instalado en el PATH%b\n" "$C_DIM" "$C_RESET"
        return
    fi
    local out
    if ! out=$(ollama ps 2>&1); then
        printf "%bollama ps no disponible (¿servicio activo?)%b\n" "$C_YELLOW" "$C_RESET"
        return
    fi
    if [[ -z "$out" ]]; then
        printf "%bSin salida de ollama ps%b\n" "$C_DIM" "$C_RESET"
        return
    fi
    printf "%s\n" "$out"
}

get_disk_space() {
    df -h -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs -x debugfs -x tracefs -x configfs -x securityfs 2>/dev/null | tail -n +2 | while read -r fs size used avail pcent mount; do
        [[ -z "$fs" ]] && continue
        [[ "$fs" == /dev/* ]] || continue
        [[ "$mount" == */efi* || "$mount" == *efi* || "$fs" == *efivarfs* ]] && continue
        
        local dev_label=$(lsblk -no name "$fs" 2>/dev/null | head -n1)
        [[ -z "$dev_label" ]] && dev_label=$(basename "$fs")
        
        if [[ "$fs" == */mapper/* || "$dev_label" =~ ^(dm-|ubuntu|vg) ]]; then
            local cur="$fs"
            for ((i=0; i<3; i++)); do
                local pk=$(lsblk -no pkname "$cur" 2>/dev/null | head -n1)
                [[ -z "$pk" ]] && break
                cur="/dev/$pk"
                if [[ "$pk" =~ ^sd[a-z]$|^nvme[0-9]+n[0-9]+$ ]]; then
                    dev_label="$pk"
                    break
                fi
                dev_label="$pk"
            done
        fi

        local base_dev="$dev_label"
        if [[ "$base_dev" =~ (nvme[0-9]+n[0-9]+) ]]; then
            base_dev="${BASH_REMATCH[1]:-$base_dev}"
        elif [[ "$base_dev" =~ (sd[a-z]) ]]; then
            base_dev="${BASH_REMATCH[1]:-$base_dev}"
        else
            base_dev="${base_dev%%[0-9]*}"
        fi

        local temp="N/A"
        if [[ "$base_dev" =~ nvme[0-9] ]]; then
            local nvme_num="${base_dev%%n*}"
            for h in /sys/class/nvme/"$nvme_num"/device/hwmon/hwmon*; do
                [[ -r "$h/temp1_input" ]] && { temp=$(( $(<"$h/temp1_input") / 1000 )); break; }
            done
            if [[ "$temp" == "N/A" ]]; then
                for h in /sys/class/hwmon/hwmon*; do
                    if grep -qi "nvme" "$h/name" 2>/dev/null && [[ -r "$h/temp1_input" ]]; then
                        temp=$(( $(<"$h/temp1_input") / 1000 ))
                        break
                    fi
                done
            fi
        elif [[ "$base_dev" =~ sd[a-z] ]]; then
            for h in /sys/class/block/"$base_dev"/device/hwmon/hwmon*; do
                [[ -r "$h/temp1_input" ]] && { temp=$(( $(<"$h/temp1_input") / 1000 )); break; }
            done
        fi
        pcent="${pcent%\%}"
        printf "%s|%s|%s|%s|%s|%s|%s\n" "$fs" "$mount" "$used" "$size" "$pcent" "$dev_label" "$temp"
    done
}

get_disk_io() {
    local -A r1 w1
    while read -r dev rsect wsect; do
        [[ "$dev" =~ ^(sd[a-z]|nvme[0-9]n[0-9]|vd[a-z]) ]] || continue
        r1["$dev"]=$rsect
        w1["$dev"]=$wsect
    done < <(awk '{print $3, $6, $10}' /proc/diskstats)

    sleep 0.2

    while read -r dev rsect wsect; do
        [[ "$dev" =~ ^(sd[a-z]|nvme[0-9]n[0-9]|vd[a-z]) ]] || continue
        local dr=$(( rsect - ${r1["$dev"]:-0} ))
        local dw=$(( wsect - ${w1["$dev"]:-0} ))
        local kb_r=$(( dr / 2 ))
        local kb_w=$(( dw / 2 ))
        local rate_r=$(( kb_r * 5 ))
        local rate_w=$(( kb_w * 5 ))
        printf "%s|%d|%d\n" "$dev" "$rate_r" "$rate_w"
    done < <(awk '{print $3, $6, $10}' /proc/diskstats)
}

format_rate() {
    local kb="$1"
    if (( kb > 1024 * 1024 )); then
        awk -v k="$kb" 'BEGIN { printf "%.1f GiB/s", k / 1024 / 1024 }'
    elif (( kb > 1024 )); then
        awk -v k="$kb" 'BEGIN { printf "%.1f MiB/s", k / 1024 }'
    else
        printf "%d KiB/s" "$kb"
    fi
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

declare SYS_CPU_USAGE SYS_CPU_TEMP SYS_CPU_FREQ SYS_RAM SYS_NVIDIA SYS_AMD SYS_INTEL SYS_DISKS_SPACE SYS_DISKS_IO SYS_OLLAMA

collect_data() {
    local tmp=$(mktemp -d) || return
    (( SHOW_CPU )) && { get_cpu_usage > "$tmp/cpu_usage" & get_cpu_temp > "$tmp/cpu_temp" & get_cpu_freq > "$tmp/cpu_freq" & }
    (( SHOW_RAM )) && get_ram > "$tmp/ram" &
    (( SHOW_GPU && GPU_NVIDIA )) && gpu_nvidia_data > "$tmp/nvidia" &
    (( SHOW_GPU && GPU_AMD ))    && gpu_amd_data    > "$tmp/amd"    &
    (( SHOW_GPU && GPU_INTEL ))  && gpu_intel_data  > "$tmp/intel"  &
    (( SHOW_DISKS )) && { get_disk_space > "$tmp/disk_space" & get_disk_io > "$tmp/disk_io" & }
    (( SHOW_OLLAMA )) && get_ollama_ps  > "$tmp/ollama" &
    wait

    [[ -f "$tmp/cpu_usage" ]] && SYS_CPU_USAGE=$(<"$tmp/cpu_usage")
    [[ -f "$tmp/cpu_temp" ]]  && SYS_CPU_TEMP=$(<"$tmp/cpu_temp")
    [[ -f "$tmp/cpu_freq" ]]  && SYS_CPU_FREQ=$(<"$tmp/cpu_freq")
    [[ -f "$tmp/ram" ]]       && SYS_RAM=$(<"$tmp/ram")
    (( GPU_NVIDIA )) && [[ -f "$tmp/nvidia" ]] && SYS_NVIDIA=$(<"$tmp/nvidia")
    (( GPU_AMD ))    && [[ -f "$tmp/amd" ]]    && SYS_AMD=$(<"$tmp/amd")
    (( GPU_INTEL ))  && [[ -f "$tmp/intel" ]]  && SYS_INTEL=$(<"$tmp/intel")
    (( SHOW_DISKS )) && {
        [[ -f "$tmp/disk_space" ]] && SYS_DISKS_SPACE=$(<"$tmp/disk_space")
        [[ -f "$tmp/disk_io" ]]    && SYS_DISKS_IO=$(<"$tmp/disk_io")
    }
    (( SHOW_OLLAMA )) && [[ -f "$tmp/ollama" ]] && SYS_OLLAMA=$(<"$tmp/ollama")
    rm -rf "$tmp"

    [[ -n "${SYS_CPU_TEMP:-}" ]] && record_temp cpu "$SYS_CPU_TEMP"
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
render_disks() {
    (( SHOW_DISKS )) || return 0
    printf "%b\n" "${C_BOLD}${C_MAGENTA}▸ Hard Drives (Storage, I/O & Temperature)${C_RESET}"
    if [[ -n "${SYS_DISKS_SPACE:-}" ]]; then
        while IFS='|' read -r fs mount used total pct dev_label temp; do
            [[ -z "$fs" ]] && continue
            local r_rate="0K" w_rate="0K"
            if [[ -n "${SYS_DISKS_IO:-}" ]]; then
                while IFS='|' read -r idev irate_r irate_w; do
                    local raw_base="${dev_label%%[0-9]*}"
                    [[ "$dev_label" =~ nvme[0-9]+n[0-9]+ ]] && raw_base="${BASH_REMATCH[1]:-$dev_label}"
                    if [[ "$idev" == "$dev_label" || "$idev" == "$raw_base" || "$fs" == *"$idev"* ]]; then
                        r_rate=$(format_rate "$irate_r")
                        w_rate=$(format_rate "$irate_w")
                        break
                    fi
                done <<< "$SYS_DISKS_IO"
            fi
            local temp_str=""
            if [[ -n "$temp" && "$temp" != "N/A" ]]; then
                local t_color
                t_color=$(colorize "$temp" "$DISK_WARN" "$DISK_CRIT")
                temp_str=$(printf " %b%s°C%b" "$t_color" "$temp" "$C_RESET")
            fi
            local clean_mount="$mount"
            [[ "$mount" != "/" ]] && clean_mount=$(basename "$mount")

            printf "  %b%-10s%b %-6s %s  %b%3s%%%b  %-12s  R:%-8s W:%-8s%s\n" \
                "$C_BOLD$C_CYAN" "[$dev_label]" "$C_RESET" \
                "$clean_mount" \
                "$(bar "${pct:-0}" 10 "$DISK_WARN" "$DISK_CRIT")" \
                "$(colorize "${pct:-0}" "$DISK_WARN" "$DISK_CRIT")" "${pct:-0}" "$C_RESET" \
                "$used/$total" \
                "$r_rate" "$w_rate" \
                "$temp_str"
        done <<< "${SYS_DISKS_SPACE:-}"
    else
        printf "  %s\n" "N/A"
    fi
}

# ---------- Rendering Functions ----------
render_cpu() {
    local cpu_rolling cpu_max
    read -r cpu_rolling cpu_max < <(prune_and_max cpu)

    printf "%b\n" "${C_BOLD}${C_MAGENTA}▸ CPU${C_RESET}"
    printf "  Usage:  %s %b%5s%%%b\n" "$(bar "${SYS_CPU_USAGE%.*}" 20 "$CPU_WARN" "$CPU_CRIT")" "$(colorize "$SYS_CPU_USAGE" "$CPU_WARN" "$CPU_CRIT")" "$SYS_CPU_USAGE" "$C_RESET"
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
        printf "  Usage:  %s %b%5s%%%b\n" "$(bar "${pct%.*}" 20 "$RAM_WARN" "$RAM_CRIT")" "$(colorize "$pct" "$RAM_WARN" "$RAM_CRIT")" "$pct" "$C_RESET"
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
        printf "    Usage:  %s %b%5s%%%b\n" "$(bar "$guse" 20 "$GPU_WARN" "$GPU_CRIT")" "$(colorize "$guse" "$GPU_WARN" "$GPU_CRIT")" "$guse" "$C_RESET"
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
                printf "    Usage:  %s %b%5s%%%b\n" "$(bar "$abusy" 20 "$GPU_WARN" "$GPU_CRIT")" "$(colorize "$abusy" "$GPU_WARN" "$GPU_CRIT")" "$abusy" "$C_RESET"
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

render_ollama() {
    (( SHOW_OLLAMA )) || return 0
    printf "\n%b\n" "${C_BOLD}${C_MAGENTA}▸ Ollama (ollama ps)${C_RESET}"
    while IFS= read -r line; do
        printf "  %s\n" "$line"
    done <<< "${SYS_OLLAMA:-}"
}

render_default() {
    printf "%b\n" "${C_BOLD}${C_CYAN}════════════════ System Monitor ════════════════${C_RESET}"
    printf "%b • Thresholds [CPU: ${CPU_WARN}/${CPU_CRIT}°C, GPU: ${GPU_WARN}/${GPU_CRIT}°C] • [c:%s r:%s g:%s d:%s o:%s]%b\n\n" \
        "${C_DIM}$(date '+%Y-%m-%d %H:%M:%S')" \
        "$( (( SHOW_CPU )) && echo ON || echo OFF )" \
        "$( (( SHOW_RAM )) && echo ON || echo OFF )" \
        "$( (( SHOW_GPU )) && echo ON || echo OFF )" \
        "$( (( SHOW_DISKS )) && echo ON || echo OFF )" \
        "$( (( SHOW_OLLAMA )) && echo ON || echo OFF )" \
        "${C_RESET}"
    
    local first=1
    if (( SHOW_CPU )); then
        render_cpu
        first=0
    fi
    if (( SHOW_RAM )); then
        (( first )) || printf "\n"
        render_ram
        first=0
    fi
    if (( SHOW_GPU )); then
        (( first )) || printf "\n"
        render_gpu
        first=0
    fi
    if (( SHOW_DISKS )); then
        (( first )) || printf "\n"
        render_disks
        first=0
    fi
    printf "\n%b\n" "${C_DIM}Window: ${WINDOW}s  •  Toggles: [c]CPU [r]RAM [g]GPU [d]Disks [o]Ollama  •  Ctrl+C to exit${C_RESET}"
}

render_compact() {
    printf "%b[%s]%b %b[c:%s r:%s g:%s d:%s o:%s]%b\n" "$C_CYAN" "$(date '+%Y-%m-%d %H:%M:%S')" "$C_RESET" "$C_DIM" \
        "$( (( SHOW_CPU )) && echo ON || echo OFF )" \
        "$( (( SHOW_RAM )) && echo ON || echo OFF )" \
        "$( (( SHOW_GPU )) && echo ON || echo OFF )" \
        "$( (( SHOW_DISKS )) && echo ON || echo OFF )" \
        "$( (( SHOW_OLLAMA )) && echo ON || echo OFF )" "$C_RESET"
    
    if (( SHOW_CPU )); then
        local cpu_t="${SYS_CPU_TEMP:-N/A}°C"
        printf "  CPU:  %b%5.1f%%%b (%s) %s\n" "$(colorize "${SYS_CPU_USAGE:-0}" "$CPU_WARN" "$CPU_CRIT")" "${SYS_CPU_USAGE:-0}" "$C_RESET" "$cpu_t" "$(bar "${SYS_CPU_USAGE%.*}" 15 "$CPU_WARN" "$CPU_CRIT")"
    fi
    if (( SHOW_RAM )); then
        local used total pct avail; read -r used total pct avail <<< "$SYS_RAM" || true
        printf "  RAM:  %b%5.1f%%%b (%s/%s GiB) %s\n" "$(colorize "${pct:-0}" "$RAM_WARN" "$RAM_CRIT")" "${pct:-0}" "$C_RESET" "$used" "$total" "$(bar "${pct%.*}" 15 "$RAM_WARN" "$RAM_CRIT")"
    fi
    if (( SHOW_GPU )); then
        local gpu_summary=$(get_all_gpus_summary)
        printf "  GPU:  %s\n" "$gpu_summary"
    fi
    if (( SHOW_DISKS )) && [[ -n "${SYS_DISKS_SPACE:-}" ]]; then
        while IFS='|' read -r fs mount _ _ pct dev_label temp; do
            [[ -z "$fs" ]] && continue
            local clean_mount="$mount"
            [[ "$mount" != "/" ]] && clean_mount=$(basename "$mount")
            printf "  DISK: %-8s (%s) %b%5s%%%b\n" "[$dev_label]" "$clean_mount" "$(colorize "${pct:-0}" "$DISK_WARN" "$DISK_CRIT")" "${pct:-0}" "$C_RESET"
        done <<< "$SYS_DISKS_SPACE"
    fi
}

render_table() {
    local cpu_rolling cpu_max; read -r cpu_rolling cpu_max < <(prune_and_max cpu)
    local used total pct avail; read -r used total pct avail <<< "$SYS_RAM" || true

    printf "%b\n" "${C_BOLD}${C_CYAN}════════════════ System Monitor (Table: $(date '+%Y-%m-%d %H:%M:%S')) ════════════════${C_RESET}"
    printf "%b\n" "${C_BOLD}${C_CYAN}┌──────────┬────────┬─────────┬──────────────────────────────────────────┐${C_RESET}"
    printf "%b\n" "${C_BOLD}${C_CYAN}│ Comp     │ Usage  │ Temp    │ Details                                  │${C_RESET}"
    printf "%b\n" "${C_BOLD}${C_CYAN}├──────────┼────────┼─────────┼──────────────────────────────────────────┤${C_RESET}"

    local cpu_u_txt=$(printf "%5.1f%%" "${SYS_CPU_USAGE:-0}")
    local cpu_t_txt=$(printf "%3s°C" "${SYS_CPU_TEMP:-N/A}")
    printf "│ %-8s │ %b%s%b │ %b%s%b   │ Freq: %-6s GHz (5m max: %s°C)       │\n" \
        "CPU" \
        "$(colorize "${SYS_CPU_USAGE:-0}" "$CPU_WARN" "$CPU_CRIT")" "$cpu_u_txt" "$C_RESET" \
        "$(colorize "${SYS_CPU_TEMP:-0}" "$CPU_WARN" "$CPU_CRIT")" "$cpu_t_txt" "$C_RESET" \
        "${SYS_CPU_FREQ:-N/A}" "$cpu_rolling"

    local ram_u_txt=$(printf "%5.1f%%" "${pct:-0}")
    printf "│ %-8s │ %b%s%b │ %-7s │ Used: %s / %s GiB                 │\n" \
        "RAM" \
        "$(colorize "${pct:-0}" "$RAM_WARN" "$RAM_CRIT")" "$ram_u_txt" "$C_RESET" \
        "N/A" "$used" "$total"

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
    printf "%b[%s]%b %b[Silent Mode Active]%b Monitoring system for critical alerts (CPU >= %s°C, GPU >= %s°C) • [o] Ollama: %s... Press Ctrl+C to exit.\n" \
        "$C_CYAN" "$(date '+%Y-%m-%d %H:%M:%S')" "$C_RESET" \
        "$C_BOLD$C_YELLOW" "$C_RESET" "$CPU_CRIT" "$GPU_CRIT" "$( (( SHOW_OLLAMA )) && echo ON || echo OFF )"
}

render_minimal() {
    local parts=()
    (( SHOW_CPU )) && parts+=("CPU: ${SYS_CPU_USAGE:-0}% (${SYS_CPU_TEMP:-N/A}°C)")
    (( SHOW_GPU )) && parts+=("GPU: $(get_all_gpus_summary)")
    if (( SHOW_RAM )); then
        local used total pct avail; read -r used total pct avail <<< "$SYS_RAM" || true
        parts+=("RAM: ${pct:-N/A}% (${used:-0}GiB)")
    fi
    if (( SHOW_DISKS )) && [[ -n "${SYS_DISKS_SPACE:-}" ]]; then
        while IFS='|' read -r fs mount _ _ pct dev_label temp; do
            [[ -z "$fs" ]] && continue
            local clean_mount="$mount"
            [[ "$mount" != "/" ]] && clean_mount=$(basename "$mount")
            parts+=("$dev_label($clean_mount): ${pct}%")
        done <<< "$SYS_DISKS_SPACE"
    fi
    local IFS=" | "
    printf "[%s] %s\n" "$(date '+%H:%M:%S')" "${parts[*]}"
}

# ---------- Execution Flow ----------
render_screen() {
    printf '\033[H'
    {
        case "$MODE" in
            default) render_default ;;
            compact) render_compact ;;
            table)   render_table ;;
            silent)  render_silent ;;
            minimal) render_minimal ;;
            *)       render_default ;;
        esac
        render_ollama
    } | sed 's/$/\x1b[K/'
    printf '\033[J'
}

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

    render_screen
}

# ---------- Main ----------
command -v sensors >/dev/null 2>&1 || echo "Warning: 'sensors' (lm-sensors) not found." >&2
command -v bc >/dev/null 2>&1 || { echo "Error: 'bc' is required." >&2; exit 1; }

detect_gpus

if [[ ! -t 1 ]]; then
    run_once
    exit 0
fi

if [[ -t 0 ]]; then
    SAVED_STTY=$(stty -g 2>/dev/null || true)
fi

cleanup() {
    [[ -n "${SAVED_STTY:-}" ]] && stty "$SAVED_STTY" 2>/dev/null || true
    [[ -n "${HIST_DIR:-}" && -d "${HIST_DIR:-}" ]] && rm -rf "$HIST_DIR"
    printf "%b\n" "$C_RESET"
    tput cnorm 2>/dev/null || true
    exit 0
}
trap cleanup INT TERM EXIT

if [[ -t 0 ]]; then
    stty -icanon -echo 2>/dev/null || true
fi

tput civis 2>/dev/null || true
printf '\033[2J\033[H'

while true; do
    run_once

    if [[ -t 0 ]]; then
        timeout_val="$INTERVAL"
        [[ "$timeout_val" =~ ^[0-9]+(\.[0-9]+)?$ ]] || timeout_val=1
        key=""
        if IFS= read -t "$timeout_val" -rsn1 key 2>/dev/null; then
            case "$key" in
                o|O)
                    if (( SHOW_OLLAMA )); then
                        SHOW_OLLAMA=0
                    else
                        SHOW_OLLAMA=1
                        SYS_OLLAMA=$(get_ollama_ps)
                    fi
                    render_screen
                    ;;
                c|C)
                    SHOW_CPU=$(( 1 - SHOW_CPU ))
                    render_screen
                    ;;
                r|R)
                    SHOW_RAM=$(( 1 - SHOW_RAM ))
                    render_screen
                    ;;
                g|G)
                    SHOW_GPU=$(( 1 - SHOW_GPU ))
                    render_screen
                    ;;
                d|D)
                    SHOW_DISKS=$(( 1 - SHOW_DISKS ))
                    render_screen
                    ;;
            esac
        fi
    else
        sleep "$INTERVAL"
    fi
done
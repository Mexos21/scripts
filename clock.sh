#!/usr/bin/env bash
# clock.sh - Uniform-width digital clock with multiple fonts ('x'), color cycling ('c'), and exit ('q')

set -uo pipefail

# Prevent computer auto-sleep / screen dimming using systemd-inhibit if available
if [[ -z "${INHIBITED:-}" ]] && command -v systemd-inhibit >/dev/null 2>&1; then
    export INHIBITED=1
    exec systemd-inhibit --what=idle:sleep --who="Terminal Clock" --why="Keeping display awake for clock" "$0" "$@"
fi

command -v xset >/dev/null 2>&1 && { xset s off -dpms 2>/dev/null || true; }

C_RESET="\033[0m"
C_BOLD="\033[1m"
C_DIM="\033[2m"

# Color palette
COLORS=(
    "\033[38;5;46m"   # Neon Green
    "\033[38;5;51m"   # Bright Cyan
    "\033[38;5;220m"  # Amber Yellow
    "\033[38;5;201m"  # Hot Pink
    "\033[38;5;33m"   # Electric Blue
    "\033[37m"        # Bright White
)
COLOR_NAMES=("Neon Green" "Bright Cyan" "Amber Yellow" "Hot Pink" "Electric Blue" "Bright White")
color_idx=0

# Fonts
FONTS=("Massive Block" "Sleek Slim" "Retro Dot")
font_idx=0

get_digit_lines() {
    local font=$1
    local d=$2
    case "$font" in
        0) # Massive Block (width 10, height 7)
            case "$d" in
                0) printf "  ██████  \n ██    ██ \n ██    ██ \n ██    ██ \n ██    ██ \n ██    ██ \n  ██████  \n" ;;
                1) printf "    ██    \n  ████    \n    ██    \n    ██    \n    ██    \n    ██    \n  ██████  \n" ;;
                2) printf "  ██████  \n ██    ██ \n       ██ \n   █████  \n ██       \n ██       \n ████████ \n" ;;
                3) printf "  ██████  \n ██    ██ \n       ██ \n   █████  \n       ██ \n ██    ██ \n  ██████  \n" ;;
                4) printf " ██    ██ \n ██    ██ \n ██    ██ \n ████████ \n       ██ \n       ██ \n       ██ \n" ;;
                5) printf " ████████ \n ██       \n ██       \n ██████   \n       ██ \n ██    ██ \n  ██████  \n" ;;
                6) printf "  ██████  \n ██       \n ██       \n ██████   \n ██    ██ \n ██    ██ \n  ██████  \n" ;;
                7) printf " ████████ \n       ██ \n      ██  \n     ██   \n    ██    \n    ██    \n    ██    \n" ;;
                8) printf "  ██████  \n ██    ██ \n ██    ██ \n  ██████  \n ██    ██ \n ██    ██ \n  ██████  \n" ;;
                9) printf "  ██████  \n ██    ██ \n ██    ██ \n  ███████ \n       ██ \n ██    ██ \n  ██████  \n" ;;
                :) printf "          \n    ██    \n    ██    \n          \n    ██    \n    ██    \n          \n" ;;
                *) printf "          \n          \n          \n          \n          \n          \n          \n" ;;
            esac
            ;;
        1) # Sleek Slim (width 8, height 7)
            case "$d" in
                0) printf "  ████  \n █    █ \n █    █ \n █    █ \n █    █ \n █    █ \n  ████  \n" ;;
                1) printf "   ██   \n █ ██   \n   ██   \n   ██   \n   ██   \n   ██   \n  ████  \n" ;;
                2) printf "  ████  \n █    █ \n     █  \n   ██   \n  █     \n █      \n ██████ \n" ;;
                3) printf "  ████  \n █    █ \n     █  \n   ███  \n     █  \n █    █ \n  ████  \n" ;;
                4) printf " █    █ \n █    █ \n █    █ \n  █████ \n      █ \n      █ \n      █ \n" ;;
                5) printf " ██████ \n █      \n █      \n  ████  \n      █ \n █    █ \n  ████  \n" ;;
                6) printf "  ████  \n █      \n █      \n  ████  \n █    █ \n █    █ \n  ████  \n" ;;
                7) printf " ██████ \n      █ \n     █  \n    █   \n   █    \n   █    \n   █    \n" ;;
                8) printf "  ████  \n █    █ \n █    █ \n  ████  \n █    █ \n █    █ \n  ████  \n" ;;
                9) printf "  ████  \n █    █ \n █    █ \n  █████ \n      █ \n █    █ \n  ████  \n" ;;
                :) printf "        \n   ██   \n   ██   \n        \n   ██   \n   ██   \n        \n" ;;
                *) printf "        \n        \n        \n        \n        \n        \n        \n" ;;
            esac
            ;;
        2) # Retro Dot (width 8, height 7)
            case "$d" in
                0) printf "  •••   \n •   •  \n •   •  \n •   •  \n •   •  \n •   •  \n  •••   \n" ;;
                1) printf "   •    \n  ••    \n   •    \n   •    \n   •    \n   •    \n  •••   \n" ;;
                2) printf "  •••   \n •   •  \n     •  \n   ••   \n  •     \n •      \n •••••• \n" ;;
                3) printf "  •••   \n •   •  \n     •  \n   •••  \n     •  \n •   •  \n  •••   \n" ;;
                4) printf " •   •  \n •   •  \n •   •  \n •••••• \n     •  \n     •  \n     •  \n" ;;
                5) printf " •••••• \n •      \n •      \n •••••  \n     •  \n •   •  \n  •••   \n" ;;
                6) printf "  •••   \n •      \n •      \n •••••  \n •   •  \n •   •  \n  •••   \n" ;;
                7) printf " •••••• \n     •  \n    •   \n   •    \n  •     \n  •     \n  •     \n" ;;
                8) printf "  •••   \n •   •  \n •   •  \n  •••   \n •   •  \n •   •  \n  •••   \n" ;;
                9) printf "  •••   \n •   •  \n •   •  \n  ••••• \n     •  \n •   •  \n  •••   \n" ;;
                :) printf "        \n   ••   \n   ••   \n        \n   ••   \n   ••   \n        \n" ;;
                *) printf "        \n        \n        \n        \n        \n        \n        \n" ;;
            esac
            ;;
    esac
}

cleanup() {
    printf "%b" "$C_RESET"
    tput cnorm 2>/dev/null || true
    command -v xset >/dev/null 2>&1 && { xset s on +dpms 2>/dev/null || true; }
    echo ""
    exit 0
}
trap cleanup INT TERM EXIT

tput civis 2>/dev/null || true
printf '\033[2J'

while true; do
    if read -t 0.1 -n 1 key 2>/dev/null; then
        case "$key" in
            c|C) color_idx=$(( (color_idx + 1) % ${#COLORS[@]} )) ;;
            x|X) font_idx=$(( (font_idx + 1) % ${#FONTS[@]} )) ;;
            q|Q) exit 0 ;;
        esac
    fi

    cols=$(tput cols)
    rows=$(tput lines)

    current_time=$(date '+%H:%M:%S')
    current_date=$(date '+%A, %B %d, %Y')

    digit_width=10
    (( font_idx > 0 )) && digit_width=8
    spacing=2
    total_width=$(( ${#current_time} * (digit_width + spacing) ))

    lines_arr=("" "" "" "" "" "" "")
    for ((i=0; i<${#current_time}; i++)); do
        char="${current_time:i:1}"
        mapfile -t dlines < <(get_digit_lines "$font_idx" "$char")
        for r in {0..6}; do
            lines_arr[$r]+="${dlines[$r]:-          }  "
        done
    done

    pad_left=$(( (cols - total_width) / 2 ))
    (( pad_left < 0 )) && pad_left=0
    padding=$(printf '%*s' "$pad_left" '')

    date_pad=$(( (cols - ${#current_date}) / 2 ))
    (( date_pad < 0 )) && date_pad=0
    date_padding=$(printf '%*s' "$date_pad" '')

    clock_height=10
    start_row=$(( (rows - clock_height) / 2 ))
    (( start_row < 1 )) && start_row=1

    printf '\033[2J'
    printf '\033[%d;1H' "$start_row"

    cur_color="${COLORS[color_idx]}"
    color_name="${COLOR_NAMES[color_idx]}"
    font_name="${FONTS[font_idx]}"

    printf "%s%b%s%b\n\n" "$date_padding" "$C_BOLD\033[38;5;250m" "$current_date" "$C_RESET"

    for r in {0..6}; do
        printf "%s%b%s%b\n" "$padding" "$cur_color" "${lines_arr[$r]}" "$C_RESET"
    done

    info_str="[Press 'c' to change color: ${color_name} | Press 'x' to change font: ${font_name} | Press 'q' to exit] (Sleep Inhibited)"
    info_pad=$(( (cols - ${#info_str}) / 2 ))
    (( info_pad < 0 )) && info_pad=0
    info_padding=$(printf '%*s' "$info_pad" '')
    printf "\n%s%b%s%b" "$info_padding" "$C_DIM" "$info_str" "$C_RESET"

    sleep 0.9
done

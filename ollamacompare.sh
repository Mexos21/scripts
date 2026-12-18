#!/usr/bin/env bash
set -euo pipefail

OLLAMA_BASE="http://localhost:11434"
OLLAMA_URL="${OLLAMA_BASE}/api/chat"
OLLAMA_PS_URL="${OLLAMA_BASE}/api/ps"
OLLAMA_GEN_URL="${OLLAMA_BASE}/api/generate"
COOLDOWN_SECS="${COOLDOWN_SECS:-20}"   # pausa entre modelos

SEARXNG_URL="http://localhost:8888/search"
MAX_TOOL_CALLS=10

# Colors (matching sysmonitor.sh style)
CYAN="\033[1;36m"
GREEN="\033[1;32m"
YELLOW="\033[1;33m"
GRAY="\033[0;90m"
RESET="\033[0m"

# Restore cursor if interrupted
trap 'tput cnorm 2>/dev/null || true' EXIT

# Check basic dependencies
for cmd in ollama curl jq; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing '$cmd'. Please install it before running this script (e.g. sudo apt install jq curl)."
    exit 1
  fi
done

# 1. Read models from ollama list
mapfile -t MODELS < <(ollama list | awk 'NR>1 && NF>0 {print $1}')

if [ "${#MODELS[@]}" -eq 0 ]; then
  echo "No models found in 'ollama list'."
  exit 1
fi

# 2. Inline multi-select menu (sysmonitor.sh style with [X] / [ ])
# All models start selected (1)
CHECKED=()
for _ in "${MODELS[@]}"; do
  CHECKED+=(1)
done

CURSOR=0
COUNT="${#MODELS[@]}"

select_models() {
  tput civis 2>/dev/null || true
  echo -e "${CYAN}=== Model Arena - Select Models ===${RESET}"

  local first_draw=1
  while true; do
    if [ "$first_draw" -eq 0 ]; then
      # Move cursor up to redraw the list in place
      tput cuu $((COUNT + 1))
    fi
    first_draw=0

    for i in "${!MODELS[@]}"; do
      local mark="[ ]"
      [ "${CHECKED[$i]}" -eq 1 ] && mark="[X]"

      if [ "$i" -eq "$CURSOR" ]; then
        echo -e "  ${GREEN}> ${mark} ${MODELS[$i]}${RESET}\033[K"
      else
        echo -e "    ${mark} ${MODELS[$i]}\033[K"
      fi
    done
    echo -e "${GRAY}Use Up/Down arrows to move, Space to toggle, 'a' to toggle all, Enter to confirm.${RESET}\033[K"

    IFS= read -rsn1 key
    if [[ "$key" == $'\x1b' ]]; then
      read -rsn2 -t 0.1 rest || true
      case "$rest" in
        "[A") (( CURSOR > 0 )) && CURSOR=$((CURSOR - 1)) || CURSOR=$((COUNT - 1)) ;;
        "[B") (( CURSOR < COUNT - 1 )) && CURSOR=$((CURSOR + 1)) || CURSOR=0 ;;
      esac
    elif [[ "$key" == " " ]]; then
      if [ "${CHECKED[$CURSOR]}" -eq 1 ]; then
        CHECKED[$CURSOR]=0
      else
        CHECKED[$CURSOR]=1
      fi
    elif [[ "$key" == "a" || "$key" == "A" ]]; then
      local all_on=1
      for c in "${CHECKED[@]}"; do [ "$c" -eq 0 ] && all_on=0 && break; done
      local new_val=1
      [ "$all_on" -eq 1 ] && new_val=0
      for i in "${!CHECKED[@]}"; do CHECKED[$i]=$new_val; done
    elif [[ "$key" == "" ]]; then
      break
    fi
  done

  tput cnorm 2>/dev/null || true
}

# Inline Yes/No menu for saving output to a .txt file
SAVE_TO_FILE=0
select_save_option() {
  local opts=("Yes - Save results to a .txt file" "No  - Display results in terminal only")
  local cur=0
  local n="${#opts[@]}"

  tput civis 2>/dev/null || true
  echo
  echo -e "${CYAN}=== Save Output Option ===${RESET}"

  local first_draw=1
  while true; do
    if [ "$first_draw" -eq 0 ]; then
      tput cuu $((n + 1))
    fi
    first_draw=0

    for i in "${!opts[@]}"; do
      if [ "$i" -eq "$cur" ]; then
        echo -e "  ${GREEN}> ${opts[$i]}${RESET}\033[K"
      else
        echo -e "    ${opts[$i]}\033[K"
      fi
    done
    echo -e "${GRAY}Use Up/Down arrows to select, Enter to confirm.${RESET}\033[K"

    IFS= read -rsn1 key
    if [[ "$key" == $'\x1b' ]]; then
      read -rsn2 -t 0.1 rest || true
      case "$rest" in
        "[A") (( cur > 0 )) && cur=$((cur - 1)) || cur=$((n - 1)) ;;
        "[B") (( cur < n - 1 )) && cur=$((cur + 1)) || cur=0 ;;
      esac
    elif [[ "$key" == "" ]]; then
      break
    fi
  done

  tput cnorm 2>/dev/null || true
  [ "$cur" -eq 0 ] && SAVE_TO_FILE=1 || SAVE_TO_FILE=0
}

select_models

SELECTED=()
for i in "${!MODELS[@]}"; do
  [ "${CHECKED[$i]}" -eq 1 ] && SELECTED+=("${MODELS[$i]}")
done

if [ "${#SELECTED[@]}" -eq 0 ]; then
  echo "No models selected. Exiting."
  exit 0
fi

select_save_option

echo
echo -e "${CYAN}Selected models (${#SELECTED[@]}):${RESET} ${SELECTED[*]}"
read -r -p "Enter your prompt: " PROMPT

if [ -z "$PROMPT" ]; then
  echo "Empty prompt. Exiting."
  exit 0
fi

# Web search tool definition for Ollama
TOOLS_JSON='[
  {
    "type": "function",
    "function": {
      "name": "web_search",
      "description": "Search the internet using SearXNG for current facts, dates, prices, news, or anything you are not completely sure about.",
      "parameters": {
        "type": "object",
        "properties": {
          "query": {
            "type": "string",
            "description": "Search query keywords"
          }
        },
        "required": ["query"]
      }
    }
  }
]'

# Query SearXNG and return top 4 clean results
search_searxng() {
  local query="$1"
  local resp
  resp=$(curl -sS --max-time 15 -G "$SEARXNG_URL" \
    --data-urlencode "q=$query" \
    --data-urlencode "format=json" 2>/dev/null) || { echo "Error querying SearXNG."; return; }

  echo "$resp" | jq -r '
    (.results // [])[:4]
    | map("- " + (.title // "Untitled") + ": " + (.content // "") + " (" + (.url // "") + ")")
    | join("\n")
  '
}

# Run curl in background while showing an animated "thinking..." spinner
call_ollama_with_spinner() {
  local model="$1"
  local payload="$2"
  local out_file="$3"
  local err_file="$4"

  curl -sS --max-time 300 "$OLLAMA_URL" \
    -H "Content-Type: application/json" \
    -d "$payload" >"$out_file" 2>"$err_file" &
  local pid=$!

  local frames=('|' '/' '-' '\')
  local i=0
  tput civis 2>/dev/null || true
  while kill -0 "$pid" 2>/dev/null; do
    printf "\r  ${YELLOW}[%s] %s is thinking...${RESET}\033[K" "${frames[$i]}" "$model" >&2
    i=$(( (i + 1) % 4 ))
    sleep 0.15
  done
  wait "$pid"
  local rc=$?
  printf "\r\033[K" >&2
  tput cnorm 2>/dev/null || true
  return "$rc"
}

is_model_loaded() {
  local m="$1"
  curl -sS --max-time 5 "$OLLAMA_PS_URL" 2>/dev/null \
    | jq -e --arg m "$m" '.models[]? | select(.name == $m or .model == $m)' >/dev/null 2>&1
}

wait_for_unload() {
  local m="$1"
  local max_wait="${2:-60}"
  local waited=0
  while is_model_loaded "$m"; do
    if (( waited >= max_wait )); then
      echo -e "  ${YELLOW}Warning: $m sigue cargado tras ${max_wait}s; sigo...${RESET}" >&2
      break
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

OUTPUT_FILE=""
if [ "$SAVE_TO_FILE" -eq 1 ]; then
  OUTPUT_FILE="modelarena_$(date +%Y%m%d_%H%M%S).txt"
  {
    echo "=========================================="
    echo "Model Arena (Web Tool Calling)"
    echo "Prompt: $PROMPT"
    echo "=========================================="
    echo
  } > "$OUTPUT_FILE"
fi

# 3. Run sequentially and unload each model when finished
TOTAL="${#SELECTED[@]}"
IDX=1

for MODEL in "${SELECTED[@]}"; do
  echo
  echo -e "${CYAN}==========================================${RESET}"
  echo -e "${CYAN}[$IDX/$TOTAL] Running: $MODEL${RESET}"
  echo -e "${CYAN}==========================================${RESET}"

  START_TIME=$(date +%s)
  MESSAGES=$(jq -n --arg p "$PROMPT" '[
    {role: "system", content: "You have access to web_search. Use it whenever a question requires current information or facts you are uncertain about. Do not invent facts."},
    {role: "user", content: $p}
  ]')

  SEARCH_COUNT=0
  RESPONSE_TEXT=""
  THINKING_LOG=""

  TMP_RESP=$(mktemp)
  TMP_ERR=$(mktemp)

  while true; do
    PAYLOAD=$(jq -n \
      --arg model "$MODEL" \
      --argjson messages "$MESSAGES" \
      --argjson tools "$TOOLS_JSON" \
      '{
        model: $model,
        messages: $messages,
        tools: $tools,
        stream: false,
        keep_alive: "5m",
        options: {temperature: 0.2}
      }')

    if ! call_ollama_with_spinner "$MODEL" "$PAYLOAD" "$TMP_RESP" "$TMP_ERR"; then
      RESPONSE_TEXT="ERROR: Request failed or timed out."
      break
    fi

    RESP=$(cat "$TMP_RESP")

    # Capture native thinking field if returned by Ollama
    THINK_PART=$(echo "$RESP" | jq -r '.message.thinking // empty')
    if [ -n "$THINK_PART" ]; then
      echo -e "  ${GRAY}[Thinking] $THINK_PART${RESET}"
      THINKING_LOG+="[Thinking] $THINK_PART"$'\n'
    fi

    # Check if the model requested a tool call
    TOOL_COUNT=$(echo "$RESP" | jq '(.message.tool_calls // []) | length')
    if [ "$TOOL_COUNT" -gt 0 ] && [ "$SEARCH_COUNT" -lt "$MAX_TOOL_CALLS" ]; then
      SEARCH_COUNT=$((SEARCH_COUNT + 1))
      MSG_OBJ=$(echo "$RESP" | jq '.message')
      QUERY=$(echo "$RESP" | jq -r '.message.tool_calls[0].function.arguments.query // empty')

      if [ -n "$QUERY" ]; then
        echo -e "  ${GREEN}-> [$MODEL] web search (#$SEARCH_COUNT): \"$QUERY\"${RESET}"
        SEARCH_RESULTS=$(search_searxng "$QUERY")
        [ -z "$SEARCH_RESULTS" ] && SEARCH_RESULTS="No results found."

        MESSAGES=$(jq -n \
          --argjson msgs "$MESSAGES" \
          --argjson assistant_msg "$MSG_OBJ" \
          --arg res "$SEARCH_RESULTS" \
          '$msgs + [$assistant_msg, {role: "tool", content: $res}]')
        continue
      fi
    fi

    RESPONSE_TEXT=$(echo "$RESP" | jq -r '.message.content // .error // "No response"')
    break
  done

  rm -f "$TMP_RESP" "$TMP_ERR"

  # 1. Descargar el modelo de verdad (CLI + /api/generate con keep_alive: 0)
  ollama stop "$MODEL" >/dev/null 2>&1 || true
  curl -sS --max-time 10 "$OLLAMA_GEN_URL" -H "Content-Type: application/json" \
    -d "$(jq -n --arg m "$MODEL" '{model: $m, keep_alive: 0}')" >/dev/null 2>&1 || true

  # 2. Esperar a que desaparezca de /api/ps
  wait_for_unload "$MODEL" 60

  # 3. Pausa de enfriamiento si quedan más modelos
  if [ "$IDX" -lt "$TOTAL" ]; then
    echo -e "  ${GRAY}Enfriando ${COOLDOWN_SECS}s antes del siguiente modelo...${RESET}"
    sleep "$COOLDOWN_SECS"
  fi

  DURATION=$(( $(date +%s) - START_TIME ))
  echo -e "${CYAN}--- $MODEL [${DURATION}s | searches: $SEARCH_COUNT] ---${RESET}"
  echo "$RESPONSE_TEXT"

  if [ "$SAVE_TO_FILE" -eq 1 ]; then
    {
      echo "[$IDX/$TOTAL] $MODEL (${DURATION}s | searches: $SEARCH_COUNT)"
      echo "------------------------------------------"
      [ -n "$THINKING_LOG" ] && echo "$THINKING_LOG"
      echo "$RESPONSE_TEXT"
      echo
      echo
    } >> "$OUTPUT_FILE"
  fi

  IDX=$((IDX + 1))
done

echo
if [ "$SAVE_TO_FILE" -eq 1 ]; then
  echo -e "${GREEN}Done. Results saved to: $OUTPUT_FILE${RESET}"
else
  echo -e "${GREEN}Done.${RESET}"
fi
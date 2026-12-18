#!/usr/bin/env bash
# ollamacompare.sh - Ollama model benchmark with tool calling (SearXNG)
set -euo pipefail

OLLAMA_BASE="${OLLAMA_BASE:-http://localhost:11434}"
OLLAMA_URL="${OLLAMA_BASE}/api/chat"
OLLAMA_PS_URL="${OLLAMA_BASE}/api/ps"
OLLAMA_GEN_URL="${OLLAMA_BASE}/api/generate"
SEARXNG_URL="${SEARXNG_URL:-http://localhost:8888/search}"

COOLDOWN_SECS="${COOLDOWN_SECS:-20}"
MAX_TOOL_CALLS="${MAX_TOOL_CALLS:-10}"
OLLAMA_MAX_TIME="${OLLAMA_MAX_TIME:-600}"

[[ "$COOLDOWN_SECS" =~ ^[0-9]+$ ]] || COOLDOWN_SECS=20
[[ "$MAX_TOOL_CALLS" =~ ^[0-9]+$ ]] || MAX_TOOL_CALLS=10
[[ "$OLLAMA_MAX_TIME" =~ ^[0-9]+$ ]] || OLLAMA_MAX_TIME=600

CYAN="\033[1;36m"
GREEN="\033[1;32m"
YELLOW="\033[1;33m"
GRAY="\033[0;90m"
RESET="\033[0m"

TMP_RESP=""
TMP_ERR=""
ACTIVE_MODEL=""
CLEANED_UP=0
CLI_OUTPUT_FILE=""
CLI_SAVE_MODE=""

cleanup() {
  [ "$CLEANED_UP" -eq 1 ] && return
  CLEANED_UP=1

  [ -n "${TMP_RESP:-}" ] && rm -f "$TMP_RESP"
  [ -n "${TMP_ERR:-}" ] && rm -f "$TMP_ERR"
  tput cnorm 2>/dev/null || true

  if [ -n "${ACTIVE_MODEL:-}" ]; then
    echo -e "\n  ${YELLOW}Unloading active model from VRAM: $ACTIVE_MODEL...${RESET}" >&2
    ollama stop "$ACTIVE_MODEL" >/dev/null 2>&1 || true
    curl -sS --max-time 5 "$OLLAMA_GEN_URL" -H "Content-Type: application/json" \
      -d "$(jq -n --arg m "$ACTIVE_MODEL" '{model: $m, prompt: "", keep_alive: 0}')" \
      >/dev/null 2>&1 || true
  fi
}

handle_signal() {
  local sig="$1"
  cleanup
  case "$sig" in
    INT)  exit 130 ;;
    TERM) exit 143 ;;
    *)    exit 1 ;;
  esac
}

trap 'cleanup' EXIT
trap 'handle_signal INT' INT
trap 'handle_signal TERM' TERM

usage() {
  cat <<'EOF'
Usage: ollamacompare.sh [options]

Options:
  --cooldown SECS   Pause between models in seconds (default: 20)
  --output FILE     Save results to FILE (skips save menu)
  --no-save         Print results to terminal only
  -h, --help        Show this help

Useful variables:
  MAX_TOOL_CALLS=10     Max web searches per model
  OLLAMA_MAX_TIME=600   Request timeout in seconds
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --cooldown)
      shift
      [[ "$#" -gt 0 && "$1" =~ ^[0-9]+$ ]] || { echo "Error: --cooldown requires an integer >= 0." >&2; exit 1; }
      COOLDOWN_SECS="$1"
      ;;
    --output)
      shift
      [[ "$#" -gt 0 && -n "$1" ]] || { echo "Error: --output requires a file path." >&2; exit 1; }
      CLI_OUTPUT_FILE="$1"
      CLI_SAVE_MODE="yes"
      ;;
    --no-save) CLI_SAVE_MODE="no" ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
  shift
done

for cmd in ollama curl jq; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Missing '$cmd' (sudo apt install jq curl)." ; exit 1; }
done

mapfile -t MODELS < <(ollama list | awk 'NR>1 && NF>0 {print $1}')
[ "${#MODELS[@]}" -gt 0 ] || { echo "No models found in 'ollama list'."; exit 1; }

CHECKED=()
for _ in "${MODELS[@]}"; do CHECKED+=(1); done
CURSOR=0
COUNT="${#MODELS[@]}"

count_checked() {
  local n=0
  for c in "${CHECKED[@]}"; do [ "$c" -eq 1 ] && n=$((n + 1)); done
  echo "$n"
}

select_models() {
  tput civis 2>/dev/null || true
  echo -e "${CYAN}=== Model Arena - Select Models ===${RESET}"
  local first_draw=1
  while true; do
    if [ "$first_draw" -eq 0 ]; then
      tput cuu $((COUNT + 2)) 2>/dev/null || true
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
    echo -e "${GRAY}Selected: $(count_checked)/${COUNT}\033[K"
    echo -e "${GRAY}Up/Down: move | Space: toggle | a: all | Enter: confirm${RESET}\033[K"

    local key
    if ! IFS= read -rsn1 key; then break; fi
    if [[ "$key" == $'\x1b' ]]; then
      local rest
      read -rsn2 -t 0.1 rest || true
      case "$rest" in
        "[A") (( CURSOR > 0 )) && CURSOR=$((CURSOR - 1)) || CURSOR=$((COUNT - 1)) ;;
        "[B") (( CURSOR < COUNT - 1 )) && CURSOR=$((CURSOR + 1)) || CURSOR=0 ;;
      esac
    elif [[ "$key" == " " ]]; then
      if [ "${CHECKED[$CURSOR]}" -eq 1 ]; then CHECKED[$CURSOR]=0; else CHECKED[$CURSOR]=1; fi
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

SAVE_TO_FILE=0
select_save_option() {
  local opts=("Yes - Save results to a .txt file" "No  - Display results in terminal only")
  local cur=0 n=2
  tput civis 2>/dev/null || true
  echo
  echo -e "${CYAN}=== Save Output Option ===${RESET}"
  local first_draw=1
  while true; do
    if [ "$first_draw" -eq 0 ]; then
      tput cuu $((n + 1)) 2>/dev/null || true
    fi
    first_draw=0
    for i in "${!opts[@]}"; do
      if [ "$i" -eq "$cur" ]; then
        echo -e "  ${GREEN}> ${opts[$i]}${RESET}\033[K"
      else
        echo -e "    ${opts[$i]}\033[K"
      fi
    done
    echo -e "${GRAY}Up/Down to select, Enter to confirm.${RESET}\033[K"

    local key
    if ! IFS= read -rsn1 key; then break; fi
    if [[ "$key" == $'\x1b' ]]; then
      local rest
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

if [ "$CLI_SAVE_MODE" = "yes" ]; then
  SAVE_TO_FILE=1
elif [ "$CLI_SAVE_MODE" = "no" ]; then
  SAVE_TO_FILE=0
else
  select_save_option
fi

echo
echo -e "${CYAN}Selected models (${#SELECTED[@]}):${RESET} ${SELECTED[*]}"
PROMPT=""
read -r -p "Enter the prompt: " PROMPT || true
if [ -z "$PROMPT" ]; then
  echo "Empty prompt. Exiting."
  exit 0
fi

TOOLS_JSON='[
  {
    "type": "function",
    "function": {
      "name": "web_search",
      "description": "Search the web with SearXNG for current facts, dates, prices, news, or anything you are not sure about.",
      "parameters": {
        "type": "object",
        "properties": {
          "query": {
            "type": "string",
            "description": "Search keywords"
          }
        },
        "required": ["query"]
      }
    }
  }
]'

search_searxng() {
  local query="$1"
  local resp http_code body

  resp=$(curl -sS --max-time 15 -w "\n%{http_code}" -G "$SEARXNG_URL" \
    --data-urlencode "q=$query" \
    --data-urlencode "format=json" 2>/dev/null) || {
    echo "Error querying SearXNG (network/timeout)."
    return
  }

  http_code="${resp##*$'\n'}"
  body="${resp%$'\n'*}"

  if ! [[ "$http_code" =~ ^[0-9]+$ ]] || [ "$http_code" -lt 200 ] || [ "$http_code" -ge 300 ]; then
    echo "Error querying SearXNG (HTTP ${http_code:-unknown})."
    return
  fi

  if ! echo "$body" | jq -e '.results | type == "array"' >/dev/null 2>&1; then
    echo "Error querying SearXNG (invalid JSON response)."
    return
  fi

  local formatted
  formatted=$(echo "$body" | jq -r '
    (.results // [])[:3]
    | map(
        "- "
        + (((.title // "Untitled") | tostring | gsub("[\\r\\n\\t]+"; " ") | .[0:100]))
        + ": "
        + (((.content // "") | tostring | gsub("[\\r\\n\\t]+"; " ") | .[0:250]))
        + " ("
        + ((.url // "") | tostring)
        + ")"
      )
    | join("\n")
  ' 2>/dev/null || true)

  if [ -z "$formatted" ]; then
    echo "No results."
  else
    echo "$formatted"
  fi
}

append_tool_message() {
  local msgs="$1" content="$2" id="${3:-}" name="${4:-}"
  jq -n --argjson msgs "$msgs" --arg content "$content" --arg id "$id" --arg name "$name" '
    $msgs + [
      ({role:"tool", content:$content}
        + (if $id != "" then {tool_call_id:$id} else {} end)
        + (if $name != "" then {tool_name:$name} else {} end))
    ]
  '
}

get_tool_meta() {
  local resp_json="$1" idx="$2" field="$3"
  echo "$resp_json" | jq -r --argjson i "$idx" --arg f "$field" '
    (.message.tool_calls[$i] // {}) as $tc
    | if $f == "id" then ($tc.id // "")
      elif $f == "name" then ($tc.function.name // "web_search")
      else "" end
  ' 2>/dev/null || true
}

extract_query_at() {
  local resp_json="$1" idx="$2"
  echo "$resp_json" | jq -r --argjson i "$idx" '
    (.message.tool_calls[$i].function.arguments // null) as $a
    | if ($a | type) == "string" then ((($a | fromjson?) // {}) | .query // empty)
      elif ($a | type) == "object" then ($a.query // empty)
      else empty end
  ' 2>/dev/null || true
}

call_ollama_with_spinner() {
  local model="$1" payload="$2" out_file="$3" err_file="$4"
  local rc=0

  curl -sS --max-time "$OLLAMA_MAX_TIME" -w "\n%{http_code}" "$OLLAMA_URL" \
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
  wait "$pid" || rc=$?
  printf "\r\033[K" >&2
  tput cnorm 2>/dev/null || true
  return "$rc"
}

is_model_loaded() {
  local m="$1"
  local base="${m%%:*}"
  curl -sS --max-time 5 "$OLLAMA_PS_URL" 2>/dev/null \
    | jq -e --arg m "$m" --arg base "$base" '
      (.models // [])[]?
      | ((.name // .model // "") | tostring) as $n
      | (($n == $m) or (($n | split(":")[0]) == $base))
    ' >/dev/null 2>&1
}

wait_for_unload() {
  local m="$1" max_wait="${2:-90}" waited=0
  while is_model_loaded "$m"; do
    if (( waited >= max_wait )); then
      echo -e "  ${YELLOW}Warning: $m is still loaded after ${max_wait}s; continuing...${RESET}" >&2
      break
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

OUTPUT_FILE=""
if [ "$SAVE_TO_FILE" -eq 1 ]; then
  OUTPUT_FILE="${CLI_OUTPUT_FILE:-modelarena_$(date +%Y%m%d_%H%M%S).txt}"
  {
    echo "=========================================="
    echo "Model Arena (Web Tool Calling)"
    echo "Date: $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "Cooldown: ${COOLDOWN_SECS}s"
    echo "Max searches: ${MAX_TOOL_CALLS}"
    echo "Ollama timeout: ${OLLAMA_MAX_TIME}s"
    echo "Prompt: $PROMPT"
    echo "=========================================="
    echo
  } > "$OUTPUT_FILE"
fi

TOTAL="${#SELECTED[@]}"
IDX=1

for MODEL in "${SELECTED[@]}"; do
  ACTIVE_MODEL="$MODEL"
  echo
  echo -e "${CYAN}==========================================${RESET}"
  echo -e "${CYAN}[$IDX/$TOTAL] Running: $MODEL${RESET}"
  echo -e "${CYAN}==========================================${RESET}"

  START_TIME=$(date +%s)
  TODAY=$(date '+%Y-%m-%d')
  SYS_PROMPT="You are a precise, skeptical assistant with access to the web_search tool. Today's date is ${TODAY}. Do not rely on your memory for dates, schedules, prices, versions, news, or facts you are not sure about. Use web_search when needed, up to the allowed search limit, then answer with what you have. When using web_search: write short, neutral queries without adding years, platforms, or assumptions not in the user's question; if a search result contradicts your prior knowledge, trust the source. Never invent facts or fill gaps, cite source URLs, and explicitly note anything you could not confirm. Always answer in the same language as the user's question."

  MESSAGES=$(jq -n --arg sys "$SYS_PROMPT" --arg p "$PROMPT" '[
    {role: "system", content: $sys},
    {role: "user", content: $p}
  ]')

  SEARCH_COUNT=0
  LAST_QUERY=""
  DUP_COUNT=0
  BAD_TOOL_COUNT=0
  FINAL_MODE=0
  RESPONSE_TEXT=""
  THINKING_LOG=""
  PROMPT_TOKENS=0
  EVAL_TOKENS=0
  EVAL_DUR_NS=0

  TMP_RESP=$(mktemp)
  TMP_ERR=$(mktemp)

  while true; do
    if [ "$SEARCH_COUNT" -ge "$MAX_TOOL_CALLS" ] && [ "$FINAL_MODE" -eq 0 ]; then
      FINAL_MODE=1
      MESSAGES=$(jq -n --argjson msgs "$MESSAGES" '
        $msgs + [{
          role: "user",
          content: "You have reached the web search limit. Do not call any more tools. Answer now using the information already retrieved and explicitly note any facts you could not confirm."
        }]
      ')
    fi

    if [ "$FINAL_MODE" -eq 1 ]; then
      PAYLOAD=$(jq -n \
        --arg model "$MODEL" \
        --argjson messages "$MESSAGES" \
        '{
          model: $model,
          messages: $messages,
          stream: false,
          keep_alive: "5m",
          options: {temperature: 0.2}
        }')
    else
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
    fi

    if ! call_ollama_with_spinner "$MODEL" "$PAYLOAD" "$TMP_RESP" "$TMP_ERR"; then
      ERR_MSG=$(cat "$TMP_ERR" 2>/dev/null || true)
      RESPONSE_TEXT="ERROR: request failed or timed out.${ERR_MSG:+ ($ERR_MSG)}"
      break
    fi

    RAW_RESP=$(cat "$TMP_RESP")
    HTTP_CODE="${RAW_RESP##*$'\n'}"
    RESP="${RAW_RESP%$'\n'*}"

    if ! [[ "$HTTP_CODE" =~ ^[0-9]+$ ]] || [ "$HTTP_CODE" -lt 200 ] || [ "$HTTP_CODE" -ge 300 ]; then
      ERR_JSON=$(echo "$RESP" | jq -r '.error // empty' 2>/dev/null || true)
      RESPONSE_TEXT="ERROR: Ollama HTTP ${HTTP_CODE:-unknown}${ERR_JSON:+ - $ERR_JSON}"
      break
    fi

    if ! echo "$RESP" | jq -e 'type == "object"' >/dev/null 2>&1; then
      RESPONSE_TEXT="ERROR: invalid JSON response from Ollama."
      break
    fi

    P_TOK=$(echo "$RESP" | jq -r '(.prompt_eval_count // 0) | floor' 2>/dev/null || echo 0)
    E_TOK=$(echo "$RESP" | jq -r '(.eval_count // 0) | floor' 2>/dev/null || echo 0)
    E_DUR=$(echo "$RESP" | jq -r '(.eval_duration // 0) | floor' 2>/dev/null || echo 0)
    [[ "$P_TOK" =~ ^[0-9]+$ ]] || P_TOK=0
    [[ "$E_TOK" =~ ^[0-9]+$ ]] || E_TOK=0
    [[ "$E_DUR" =~ ^[0-9]+$ ]] || E_DUR=0

    PROMPT_TOKENS=$((PROMPT_TOKENS + P_TOK))
    EVAL_TOKENS=$((EVAL_TOKENS + E_TOK))
    EVAL_DUR_NS=$((EVAL_DUR_NS + E_DUR))

    THINK_PART=$(echo "$RESP" | jq -r '.message.thinking // empty' 2>/dev/null || true)
    if [ -n "$THINK_PART" ]; then
      THINKING_LOG+="[Thinking] $THINK_PART"$'\n'
      preview="${THINK_PART:0:1500}"
      [ "${#THINK_PART}" -gt 1500 ] && preview+=" ... (truncated)"
      echo -e "  ${GRAY}[Thinking] ${preview}${RESET}"
    fi

    TOOL_COUNT=$(echo "$RESP" | jq -r '(.message.tool_calls // []) | length' 2>/dev/null || echo 0)
    [[ "$TOOL_COUNT" =~ ^[0-9]+$ ]] || TOOL_COUNT=0

    if [ "$TOOL_COUNT" -gt 0 ] && [ "$FINAL_MODE" -eq 0 ]; then
      ASSISTANT_MSG=$(echo "$RESP" | jq -c '
        .message
        | {role: (.role // "assistant"), content: (.content // ""), tool_calls: .tool_calls}
        | with_entries(select(.value != null))
      ' 2>/dev/null || echo '{"role":"assistant","content":"","tool_calls":[]}')

      MESSAGES=$(jq -n --argjson msgs "$MESSAGES" --argjson am "$ASSISTANT_MSG" '$msgs + [$am]')

      for ((ti=0; ti<TOOL_COUNT; ti++)); do
        TC_ID=$(get_tool_meta "$RESP" "$ti" id)
        TC_NAME=$(get_tool_meta "$RESP" "$ti" name)
        QUERY=$(extract_query_at "$RESP" "$ti")

        if [ "$SEARCH_COUNT" -ge "$MAX_TOOL_CALLS" ]; then
          MESSAGES=$(append_tool_message "$MESSAGES" "Search limit reached; no further search executed." "$TC_ID" "$TC_NAME")
          FINAL_MODE=1
          continue
        fi

        if [ -z "$QUERY" ]; then
          BAD_TOOL_COUNT=$((BAD_TOOL_COUNT + 1))
          MESSAGES=$(append_tool_message "$MESSAGES" "Error: no search query provided." "$TC_ID" "$TC_NAME")
          continue
        fi

        if [ "$QUERY" = "$LAST_QUERY" ]; then
          DUP_COUNT=$((DUP_COUNT + 1))
          MESSAGES=$(append_tool_message "$MESSAGES" "Duplicate query; use the information already retrieved." "$TC_ID" "$TC_NAME")
          continue
        fi

        LAST_QUERY="$QUERY"
        SEARCH_COUNT=$((SEARCH_COUNT + 1))
        echo -e "  ${GREEN}-> [$MODEL] web search (#$SEARCH_COUNT): \"$QUERY\"${RESET}"
        SEARCH_RESULTS=$(search_searxng "$QUERY")
        MESSAGES=$(append_tool_message "$MESSAGES" "$SEARCH_RESULTS" "$TC_ID" "$TC_NAME")
      done

      if [ "$SEARCH_COUNT" -ge "$MAX_TOOL_CALLS" ] || [ "$DUP_COUNT" -ge 2 ] || [ "$BAD_TOOL_COUNT" -ge 2 ]; then
        FINAL_MODE=1
        MESSAGES=$(jq -n --argjson msgs "$MESSAGES" '
          $msgs + [{
            role: "user",
            content: "You have reached the search limit or queries are repeating. Do not call any more tools. Answer now with the information already retrieved and note anything you could not confirm."
          }]
        ')
      fi

      continue
    fi

    RESPONSE_TEXT=$(echo "$RESP" | jq -r '.message.content // .error // empty' 2>/dev/null || true)
    if [ -z "$RESPONSE_TEXT" ]; then
      RESPONSE_TEXT="(No final text response; the model did not complete its answer.)"
    fi
    break
  done

  DURATION=$(( $(date +%s) - START_TIME ))

  rm -f "$TMP_RESP" "$TMP_ERR"
  TMP_RESP=""
  TMP_ERR=""

  if is_model_loaded "$MODEL"; then
    ollama stop "$MODEL" >/dev/null 2>&1 || true
    curl -sS --max-time 10 "$OLLAMA_GEN_URL" -H "Content-Type: application/json" \
      -d "$(jq -n --arg m "$MODEL" '{model: $m, prompt: "", keep_alive: 0}')" \
      >/dev/null 2>&1 || true
    wait_for_unload "$MODEL" 90
  fi
  ACTIVE_MODEL=""

  if [ "$IDX" -lt "$TOTAL" ]; then
    echo -e "  ${GRAY}Cooling down for ${COOLDOWN_SECS}s before next model...${RESET}"
    sleep "$COOLDOWN_SECS"
  fi

  EVAL_TPS="n/a"
  if [ "$EVAL_TOKENS" -gt 0 ] && [ "$EVAL_DUR_NS" -gt 0 ]; then
    EVAL_TPS=$(awk -v t="$EVAL_TOKENS" -v ns="$EVAL_DUR_NS" 'BEGIN { printf "%.1f", (t / (ns / 1e9)) }')
  fi

  METRICS="${DURATION}s | searches: $SEARCH_COUNT | prompt_tok: $PROMPT_TOKENS | eval_tok: $EVAL_TOKENS | tok/s: $EVAL_TPS"
  echo -e "${CYAN}--- $MODEL [$METRICS] ---${RESET}"
  echo "$RESPONSE_TEXT"

  if [ "$SAVE_TO_FILE" -eq 1 ]; then
    {
      echo "[$IDX/$TOTAL] $MODEL ($METRICS)"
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
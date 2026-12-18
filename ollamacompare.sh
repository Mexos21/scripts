#!/usr/bin/env bash
set -euo pipefail

OLLAMA_URL="http://localhost:11434/api/chat"
SEARXNG_URL="http://localhost:8888/search"
MAX_TOOL_CALLS=2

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

SELECTED=()

# 2. Interactive selector (whiptail if available, otherwise simple text menu)
if command -v whiptail >/dev/null 2>&1; then
  OPTIONS=()
  for m in "${MODELS[@]}"; do
    OPTIONS+=("$m" "" "ON")
  done

  SELECTION=$(whiptail --title "Model Arena (Web Tool Calling)" \
    --checklist "Use ↑/↓ to navigate, SPACE to toggle, and ENTER to confirm:" \
    20 70 12 \
    "${OPTIONS[@]}" \
    3>&1 1>&2 2>&3) || { echo "Cancelled."; exit 0; }

  # Strip quotes from whiptail output
  for item in $SELECTION; do
    SELECTED+=("${item//\"/}")
  done
else
  echo "Available models:"
  for i in "${!MODELS[@]}"; do
    printf "  [%d] %s\n" "$((i + 1))" "${MODELS[$i]}"
  done
  read -r -p "Enter model numbers separated by spaces (Enter = all): " NUMS
  if [ -z "$NUMS" ]; then
    SELECTED=("${MODELS[@]}")
  else
    for n in $NUMS; do
      if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#MODELS[@]}" ]; then
        SELECTED+=("${MODELS[$((n - 1))]}")
      fi
    done
  fi
fi

if [ "${#SELECTED[@]}" -eq 0 ]; then
  echo "No models selected. Exiting."
  exit 0
fi

echo
echo "Selected models (${#SELECTED[@]}): ${SELECTED[*]}"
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

OUTPUT_FILE="modelarena_$(date +%Y%m%d_%H%M%S).md"
{
  echo "# Model Arena (Web Tool Calling)"
  echo
  echo "**Prompt:** $PROMPT"
  echo
} > "$OUTPUT_FILE"

# 3. Run sequentially and unload each model when finished
TOTAL="${#SELECTED[@]}"
IDX=1

for MODEL in "${SELECTED[@]}"; do
  echo
  echo "=========================================="
  echo "[$IDX/$TOTAL] Running: $MODEL"
  echo "=========================================="

  START_TIME=$(date +%s)
  MESSAGES=$(jq -n --arg p "$PROMPT" '[
    {role: "system", content: "You have access to web_search. Use it whenever a question requires current information or facts you are uncertain about. Do not invent facts."},
    {role: "user", content: $p}
  ]')

  SEARCH_COUNT=0
  RESPONSE_TEXT=""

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

    if ! RESP=$(curl -sS --max-time 300 "$OLLAMA_URL" \
      -H "Content-Type: application/json" \
      -d "$PAYLOAD"); then
      RESPONSE_TEXT="ERROR: Request failed or timed out."
      break
    fi

    # Check if the model requested a tool call
    TOOL_COUNT=$(echo "$RESP" | jq '(.message.tool_calls // []) | length')
    if [ "$TOOL_COUNT" -gt 0 ] && [ "$SEARCH_COUNT" -lt "$MAX_TOOL_CALLS" ]; then
      SEARCH_COUNT=$((SEARCH_COUNT + 1))
      MSG_OBJ=$(echo "$RESP" | jq '.message')
      QUERY=$(echo "$RESP" | jq -r '.message.tool_calls[0].function.arguments.query // empty')

      if [ -n "$QUERY" ]; then
        echo "  -> [$MODEL] web search (#$SEARCH_COUNT): \"$QUERY\""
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

  # Unload model from VRAM after finishing all rounds
  curl -sS "$OLLAMA_URL" -H "Content-Type: application/json" \
    -d "$(jq -n --arg m "$MODEL" '{model: $m, keep_alive: 0}')" >/dev/null || true

  DURATION=$(( $(date +%s) - START_TIME ))
  echo "--- $MODEL [${DURATION}s | searches: $SEARCH_COUNT] ---"
  echo "$RESPONSE_TEXT"

  {
    echo "## $MODEL (${DURATION}s | searches: $SEARCH_COUNT)"
    echo
    echo "$RESPONSE_TEXT"
    echo
    echo "---"
    echo
  } >> "$OUTPUT_FILE"

  IDX=$((IDX + 1))
done

echo
echo "Done. Results saved to: $OUTPUT_FILE"
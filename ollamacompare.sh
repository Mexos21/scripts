#!/usr/bin/env bash
set -euo pipefail

OLLAMA_URL="http://localhost:11434/api/chat"

# Comprobar dependencias básicas
for cmd in ollama curl jq; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Falta '$cmd'. Instálalo antes de ejecutar el script (ej: sudo apt install jq curl)."
    exit 1
  fi
done

# 1. Leer modelos desde ollama list
mapfile -t MODELOS < <(ollama list | awk 'NR>1 && NF>0 {print $1}')

if [ "${#MODELOS[@]}" -eq 0 ]; then
  echo "No se encontraron modelos en 'ollama list'."
  exit 1
fi

ELEGIDOS=()

# 2. Selector interactivo (whiptail si está disponible, si no menú simple)
if command -v whiptail >/dev/null 2>&1; then
  OPCIONES=()
  for m in "${MODELOS[@]}"; do
    OPCIONES+=("$m" "" "ON")
  done

  SELECCION=$(whiptail --title "Comparador de Ollama" \
    --checklist "Usa ↑/↓ para moverte, ESPACIO para marcar/desmarcar y ENTER para confirmar:" \
    20 70 12 \
    "${OPCIONES[@]}" \
    3>&1 1>&2 2>&3) || { echo "Cancelado."; exit 0; }

  # Limpiar comillas de la salida de whiptail
  for item in $SELECCION; do
    ELEGIDOS+=("${item//\"/}")
  done
else
  echo "Modelos disponibles:"
  for i in "${!MODELOS[@]}"; do
    printf "  [%d] %s\n" "$((i + 1))" "${MODELOS[$i]}"
  done
  read -r -p "Escribe los números a probar separados por espacio (Enter = todos): " NUMS
  if [ -z "$NUMS" ]; then
    ELEGIDOS=("${MODELOS[@]}")
  else
    for n in $NUMS; do
      if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#MODELOS[@]}" ]; then
        ELEGIDOS+=("${MODELOS[$((n - 1))]}")
      fi
    done
  fi
fi

if [ "${#ELEGIDOS[@]}" -eq 0 ]; then
  echo "No has seleccionado ningún modelo. Saliendo."
  exit 0
fi

echo
echo "Modelos seleccionados (${#ELEGIDOS[@]}): ${ELEGIDOS[*]}"
read -r -p "Escribe tu prompt: " PROMPT

if [ -z "$PROMPT" ]; then
  echo "Prompt vacío. Saliendo."
  exit 0
fi

ARCHIVO="comparacion_$(date +%Y%m%d_%H%M%S).md"
{
  echo "# Comparación de modelos Ollama"
  echo
  echo "**Prompt:** $PROMPT"
  echo
} > "$ARCHIVO"

# 3. Ejecutar uno a uno (secuencial) y descargar al terminar
TOTAL="${#ELEGIDOS[@]}"
IDX=1

for MODELO in "${ELEGIDOS[@]}"; do
  echo
  echo "=========================================="
  echo "[$IDX/$TOTAL] Ejecutando:$MODELO"
  echo "=========================================="

  INICIO=$(date +%s)

  PAYLOAD=$(jq -n \
    --arg model "$MODELO" \
    --arg prompt "$PROMPT" \
    '{
      model: $model,
      messages: [{role: "user", content: $prompt}],
      stream: false,
      keep_alive: 0,
      options: {temperature: 0.2}
    }')

  if RESP=$(curl -sS --max-time 300 "$OLLAMA_URL" \
    -H "Content-Type: application/json" \
    -d "$PAYLOAD"); then
    DURACION=$(($(date +%s) - INICIO ))
    TEXTO=$(echo "$RESP" | jq -r '.message.content // .error // "Sin respuesta"')
    echo "--- $MODELO [${DURACION}s] ---"
    echo "$TEXTO"
  else
    DURACION=$(($(date +%s) - INICIO ))
    TEXTO="ERROR: Falló la petición o se agotó el tiempo de espera."
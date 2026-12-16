#!/usr/bin/env bash

set -euo pipefail

command -v nsxiv >/dev/null || { echo "Missing nsxiv: sudo apt install nsxiv"; exit 1; }

# --- Ask for parent folder (or use zenity if available) ---
if command -v zenity >/dev/null 2>&1; then
    PARENT=$(zenity --file-selection --directory --title="Parent folder of the photos")
else
    read -rp "Parent folder (e.g., ~/Photos): " PARENT
    PARENT="${PARENT/#\~/$HOME}"
fi
[[ -z "$PARENT" || ! -d "$PARENT" ]] && { echo "Invalid folder."; exit 1; }

# --- Ask for destination ---
if command -v zenity >/dev/null 2>&1; then
    DEST=$(zenity --file-selection --directory --title="Destination folder for selection")
else
    read -rp "Destination folder (e.g., ~/Selection): " DEST
    DEST="${DEST/#\~/$HOME}"
fi
[[ -z "$DEST" ]] && { echo "Invalid destination."; exit 1; }
mkdir -p "$DEST"

# --- Collect ALL images from all subfolders ---
mapfile -t FILES < <(find "$PARENT" -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.heic' \) | sort)
(( ${#FILES[@]} == 0 )) && { echo "No photos found in $PARENT"; exit 1; }

echo "Found ${#FILES[@]} photos. Mark with 'm', exit with 'q'."
echo "Arrows/j/k: navigate | m: mark | q: finish"

# --- Open nsxiv in output mode (returns marked ones) ---
mapfile -t MARKED < <(nsxiv -o -t "${FILES[@]}" 2>/dev/null || true)
(( ${#MARKED[@]} == 0 )) && { echo "Nothing marked. Exiting."; exit 0; }

# --- For each marked one, copy JPEG + paired RAW ---
COPIED=0
shopt -s nullglob nocaseglob
for jpg in "${MARKED[@]}"; do
    # JPEG folder: .../YYYY-MM-DD/jpeg/
    jpeg_dir="$(dirname "$jpg")"
    date_dir="$(dirname "$jpeg_dir")"
    raw_dir="$date_dir/raw"

    stem="$(basename "${jpg%.*}")"
    cp -v "$jpg" "$DEST/" && ((COPIED++))

    if [[ -d "$raw_dir" ]]; then
        for raw in "$raw_dir/$stem".{nef,NEF,cr2,CR2,cr3,CR3,arw,ARW,dng,DNG,raf,RAF,orf,ORF}; do
            [[ -f "$raw" ]] && cp -v "$raw" "$DEST/"
        done
    fi
done

echo
echo "Done: $COPIED marked JPEGs (+ paired RAWs) copied to $DEST"
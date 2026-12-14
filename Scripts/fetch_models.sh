#!/bin/bash
# Download whisper.cpp ggml models + the Silero VAD model.
# Resumable (curl -C -), records sha256 + byte size for every file.
set -uo pipefail

DEST="${KULAK_MODEL_DIR:-$HOME/Library/Application Support/Kulak/models}"
mkdir -p "$DEST"
BASE=https://huggingface.co/ggerganov/whisper.cpp/resolve/main
VADBASE=https://huggingface.co/ggml-org/whisper-vad/resolve/main

get() {
  local url="$1" name="$2"
  echo "--- $name"
  if [ -f "$DEST/$name" ]; then
    local have remote
    have=$(stat -f%z "$DEST/$name")
    remote=$(curl -sIL "$url" | grep -i '^content-length:' | tail -1 | tr -d '\r' | awk '{print $2}')
    if [ "$have" = "$remote" ]; then echo "    already complete ($have bytes), skipping"; return 0; fi
    echo "    partial ($have / $remote), resuming"
  fi
  curl -L --fail --retry 5 --retry-delay 3 -C - -o "$DEST/$name" "$url" \
    --progress-bar 2>&1 | tail -1
}

get "$BASE/ggml-large-v3-q5_0.bin"        ggml-large-v3-q5_0.bin
get "$BASE/ggml-large-v3.bin"             ggml-large-v3.bin
get "$BASE/ggml-large-v3-turbo-q5_0.bin"  ggml-large-v3-turbo-q5_0.bin
get "$VADBASE/ggml-silero-v5.1.2.bin"     ggml-silero-v5.1.2.bin

echo
echo "=== manifest ==="
: > "$DEST/MANIFEST.txt"
for f in "$DEST"/*.bin; do
  [ -f "$f" ] || continue
  sz=$(stat -f%z "$f")
  sha=$(shasum -a 256 "$f" | awk '{print $1}')
  printf "%-34s %12s bytes  sha256=%s\n" "$(basename "$f")" "$sz" "$sha" | tee -a "$DEST/MANIFEST.txt"
done
echo
df -h /System/Volumes/Data | tail -1
echo "FETCH_MODELS_OK"

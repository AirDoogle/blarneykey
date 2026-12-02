#!/bin/bash
# Adds the Parakeet engine: Parakeet TDT 0.6B v3 on the Neural Engine, via FluidAudio
# (Apache-2.0). Measured on an M5 Pro against WhisperKit large-v3-turbo on the same
# dictation: about 0.2 s instead of 1.8 s, the Words list still applies, and about
# 100 MB of memory instead of about 210 MB.
#
# Builds the helper from Engines/Parakeet (Swift Package Manager fetches FluidAudio),
# puts it in models/parakeet, then transcribes a scrap of speech once so the models are
# downloaded from Hugging Face (about 600 MB) and compiled for this Mac's Neural Engine
# now rather than on your first dictation. Afterwards nothing needs the network.
set -euo pipefail

PROJECT="$(cd "$(dirname "$0")" && pwd)"
TARGET="$PROJECT/models/${1:-parakeet}"
HELPER="blarneykey-parakeet"

echo "==> Building the Parakeet helper"
swift build -c release --package-path "$PROJECT/Engines/Parakeet"
mkdir -p "$TARGET"
cp "$PROJECT/Engines/Parakeet/.build/release/$HELPER" "$TARGET/$HELPER"

echo "==> Downloading and compiling the models (first run takes a minute or two)"
SAMPLE="$(mktemp -d)/sample.wav"
say -o "$SAMPLE" --data-format=LEI16@16000 "BlarneyKey is ready." >/dev/null 2>&1
WORDS="$(mktemp)"
printf 'BlarneyKey\n' > "$WORDS"
TEXT="$("$TARGET/$HELPER" transcribe "$SAMPLE" --vocabulary-file "$WORDS" 2>/dev/null)"
rm -f "$SAMPLE" "$WORDS"
echo "    heard: $TEXT"

echo
echo "Done. In BlarneyKey, open Settings → Model and choose \"$(basename "$TARGET") (Parakeet)\"."
echo "To go back, choose your WhisperKit model there again."

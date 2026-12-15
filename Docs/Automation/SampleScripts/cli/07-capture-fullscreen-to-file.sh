#!/usr/bin/env bash
set -euo pipefail
# This sample allows replacement. Omit --overwrite to preserve a file created during export.

SSSCTL="${SSSCTL:-/Applications/SnipSnipSnip.app/Contents/Library/Helpers/snipsnipsnipctl}"
OUTPUT_DIR="${OUTPUT_DIR:-$HOME/Downloads}"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUTPUT_PATH="$OUTPUT_DIR/fullscreen-$STAMP.png"

"$SSSCTL" --json capture fullscreen --display current --output "$OUTPUT_PATH" --format png --overwrite

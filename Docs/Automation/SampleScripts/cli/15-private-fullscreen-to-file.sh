#!/usr/bin/env bash
set -euo pipefail
# This sample allows replacement. Omit --overwrite to preserve a file created during export.

# The Private screenshot stays open. Save or discard it before the next unattended new capture.

SSSCTL="${SSSCTL:-/Applications/SnipSnipSnip.app/Contents/Library/Helpers/snipsnipsnipctl}"
OUTPUT_DIR="${OUTPUT_DIR:-$HOME/Downloads}"

"$SSSCTL" --json capture fullscreen --private --output "$OUTPUT_DIR/private-capture.png" --format png --overwrite

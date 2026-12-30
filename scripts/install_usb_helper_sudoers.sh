#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HELPER="$ROOT/build/FastCapture.app/Contents/Helpers/FastCaptureUSBHelper"
if [[ ! -x "$HELPER" ]]; then
    HELPER="$ROOT/.build/release/FastCaptureUSBHelper"
fi
if [[ ! -x "$HELPER" ]]; then
    echo "FastCaptureUSBHelper not found. Run 'make app' first." >&2
    exit 1
fi

RULE="$(whoami) ALL=(root) NOPASSWD: $HELPER"
echo "This allows passwordless sudo ONLY for:"
echo "  $HELPER"
echo ""
echo "Run the following command to install /etc/sudoers.d/fastcapture:"
echo "  echo '$RULE' | sudo tee /etc/sudoers.d/fastcapture && sudo chmod 0440 /etc/sudoers.d/fastcapture"

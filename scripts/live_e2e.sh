#!/bin/bash
# Runs a real spoken conversation against the Live API. Needs OPENAI_API_KEY; costs a few cents.
# Usage: scripts/live_e2e.sh [report.md]
set -euo pipefail
: "${OPENAI_API_KEY:?Set OPENAI_API_KEY}"
root="$(cd "$(dirname "$0")/.." && pwd)"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
swiftc -swift-version 5 -parse-as-library "$root/HelpfulHelper/LiveSession.swift" "$root/HelpfulHelper/MemoryWriter.swift" "$root/HelpfulHelper/PCMConverter.swift" "$root/scripts/live_e2e.swift" -o "$build/live_e2e"
"$build/live_e2e" "${1:-$build/report.md}"

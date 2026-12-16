#!/bin/bash
# Send only the recognized text of the two fixed say fixtures.
set -euo pipefail
cd "$(dirname "$0")"
output="$(./test-audio.sh "${1:-target/Steno.app}")"
printf '%s\n' "$output"
first="$(printf '%s\n' "$output" | sed -n 's/^Synthetic Maya .* ms: //p' | sed -n '1p')"
second="$(printf '%s\n' "$output" | sed -n 's/^Synthetic Leo .* ms: //p' | sed -n '1p')"
test -n "$first" && test -n "$second" || { echo "Missing fixture transcript" >&2; exit 1; }
STENO_FIXTURE_FIRST="$first" STENO_FIXTURE_PHRASE="$second" \
  cargo test --locked -p steno-peer --test pair -- --nocapture

STENO_FIXTURE_FIRST="$first" STENO_FIXTURE_PHRASE="$second" \
  python3 tests/nearby.py "${1:-target/Steno.app}"

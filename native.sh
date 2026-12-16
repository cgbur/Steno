#!/bin/bash
set -eu
cd "$(dirname "$0")"
src=target/transcribe.cpp
rev=fcdf11ce393741db1bf7a84c9d3b6d74c6684866
if [ ! -d "$src/.git" ]; then
  git init "$src"
fi
if ! git -C "$src" rev-parse --verify HEAD >/dev/null 2>&1; then
  git -C "$src" fetch --depth 1 https://github.com/handy-computer/transcribe.cpp "$rev"
  git -C "$src" checkout --detach FETCH_HEAD
fi
test "$(git -C "$src" rev-parse HEAD)" = "$rev"
out=${STENO_ASR_BUILD:-target/asr}
cmake -S "$src" -B "$out" -DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-}" -DTRANSCRIBE_METAL=OFF -DGGML_CCACHE=OFF -DCMAKE_BUILD_TYPE=Release -DTRANSCRIBE_BUILD_TESTS=OFF -DTRANSCRIBE_BUILD_EXAMPLES=OFF
cmake --build "$out" -j 6

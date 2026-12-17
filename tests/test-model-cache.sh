#!/bin/bash
# Run after ./native.sh. Offline unless explicitly invoked with --download. Pass --models to probe local GGUF fixtures.
set -euo pipefail
cd "$(dirname "$0")/.."
assets=()
if [[ $# == 1 && $1 == --models ]]; then
  assets=(models/cohere-transcribe-2.0-nano-Q8_0.gguf models/silero-vad-v6.2-F32.gguf)
elif [[ $# == 1 && $1 == --download ]]; then
  assets=(--download)
elif [[ $# != 0 ]]; then
  echo "Usage: tests/test-model-cache.sh [--models|--download]" >&2
  exit 1
fi
mkdir -p target
work=$(mktemp -d target/model-test.XXXXXXXX)
trap 'rm -f "$work/check"; rmdir "$work"' EXIT
/usr/bin/swiftc -swift-version 5 -module-cache-path target/modules -parse-as-library \
  -I target/transcribe.cpp/include -import-objc-header mac/Bridge.h \
  mac/Audio.swift mac/AudioQueue.swift mac/ModelStore.swift tests/ModelCheck.swift \
  target/asr/src/libtranscribe.a target/asr/ggml/src/*.a -lc++ -framework Accelerate -o "$work/check"
"$work/check" ${assets[@]+"${assets[@]}"}

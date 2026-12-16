#!/bin/bash
set -eu
cd "$(dirname "$0")"
(cd infra/relay && cargo build --locked --example rehearsal)
./native.sh
cargo build --locked
mkdir -p target/ui
# Compile the check extension in the same file as the private view actions.
cat mac/Steno.swift tests/SessionCheck.swift >target/ui/Steno.swift
flags=(-D STENO_UI_CHECK)
if [[ "${STENO_RENDER_SAMPLE:-}" == 1 ]]; then
  flags+=(-D STENO_RENDER_SAMPLE)
  cat tests/StageMovie.swift >>target/ui/Steno.swift
fi
sources=()
for file in mac/*.swift; do
  if [[ "$file" != mac/Steno.swift ]]; then sources+=("$file"); fi
done
/usr/bin/swiftc "${flags[@]}" \
  -I target/transcribe.cpp/include target/asr/src/libtranscribe.a target/asr/ggml/src/*.a \
  -lc++ -framework Accelerate -swift-version 5 -parse-as-library \
  -module-cache-path target/modules -import-objc-header mac/Bridge.h \
  "${sources[@]}" tests/PilotCheck.swift target/ui/Steno.swift target/debug/libsteno_mac.a -o target/ui/check
target/ui/check

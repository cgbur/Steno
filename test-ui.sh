#!/bin/bash
set -eu
cd "$(dirname "$0")"
./native.sh
cargo build --locked
mkdir -p target/ui
# Compile the check extension in the same file as the private view actions.
cat mac/Steno.swift tests/SessionCheck.swift >target/ui/Steno.swift
sources=()
for file in mac/*.swift; do
  if [[ "$file" != mac/Steno.swift ]]; then sources+=("$file"); fi
done
/usr/bin/swiftc -D STENO_UI_CHECK \
  -I target/transcribe.cpp/include target/asr/src/libtranscribe.a target/asr/ggml/src/*.a \
  -lc++ -framework Accelerate -swift-version 5 -parse-as-library \
  -module-cache-path target/modules -import-objc-header mac/Bridge.h \
  "${sources[@]}" target/ui/Steno.swift target/debug/libsteno_mac.a -o target/ui/check
target/ui/check

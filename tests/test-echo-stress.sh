#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
cargo build --release --locked -p steno-mac
mkdir -p target/ui
swiftc -O -swift-version 5 -parse-as-library -I target/transcribe.cpp/include \
  -module-cache-path target/modules -import-objc-header mac/Bridge.h \
  tests/EchoStress.swift mac/EchoCancellation.swift target/release/libsteno_mac.a \
  -o target/ui/test-stress
target/ui/test-stress

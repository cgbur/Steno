#!/bin/bash
set -eu
cd "$(dirname "$0")"
./native.sh
cargo build --locked
bundle=target/Steno.app
if [ "${1:-}" = --preview ]; then bundle=target/StenoPreview.app; fi
if [ "${1:-}" = --review ]; then bundle=target/StenoReview.app; fi
if [ "${1:-}" = --showcase ]; then bundle=target/StenoShowcase.app; fi
if [ -f "$bundle/Contents/MacOS/Steno" ] && /usr/sbin/lsof -t "$bundle/Contents/MacOS/Steno" >/dev/null; then
  echo "$bundle is running. Use a separate bundle to preserve the session." >&2
  exit 1
fi
mkdir -p "$bundle/Contents/MacOS"
/bin/cp mac/Info.plist "$bundle/Contents/"
if [ "$bundle" = target/StenoPreview.app ]; then
  plutil -replace CFBundleName -string "Steno Preview" "$bundle/Contents/Info.plist"
  plutil -replace CFBundleIdentifier -string local.steno.preview "$bundle/Contents/Info.plist"
elif [ "$bundle" = target/StenoShowcase.app ]; then
  plutil -replace CFBundleName -string "Steno Showcase" "$bundle/Contents/Info.plist"
  plutil -replace CFBundleIdentifier -string local.steno.showcase "$bundle/Contents/Info.plist"
elif [ "$bundle" = target/StenoReview.app ]; then
  plutil -replace CFBundleName -string "Steno Review" "$bundle/Contents/Info.plist"
  plutil -replace CFBundleIdentifier -string local.steno.review "$bundle/Contents/Info.plist"
fi
mkdir -p "$bundle/Contents/Resources"
model=cohere-transcribe-2.0-nano-Q8_0.gguf
if [ ! -f "models/$model" ] || [ ! -f models/silero-vad-v6.2-F32.gguf ]; then ./model.sh; fi
cp models/silero-vad-v6.2-F32.gguf "models/$model" "$bundle/Contents/Resources/"
/usr/bin/swiftc \
  -I target/transcribe.cpp/include target/asr/src/libtranscribe.a \
  target/asr/ggml/src/*.a \
  -lc++ -framework Accelerate -swift-version 5 -parse-as-library \
  -module-cache-path target/modules -import-objc-header mac/Bridge.h \
  mac/*.swift target/debug/libsteno_mac.a -o "$bundle/Contents/MacOS/Steno"
/usr/bin/codesign --force --sign - "$bundle"

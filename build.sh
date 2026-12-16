#!/bin/bash
set -eu
cd "$(dirname "$0")"
./native.sh
cargo build --locked
variant=""
case "${1:-}" in
  "") ;;
  --directory) variant=Directory ;;
  --pair) variant=Pair ;;
  --mailbox) variant=Mailbox ;;
  --people) variant=People ;;
  --threads) variant=Threads ;;
  --studio) variant=Studio ;;
  --preview) variant=Preview ;;
  --review) variant=Review ;;
  --showcase) variant=Showcase ;;
  --stream) variant=Stream ;;
  --flow) variant=Flow ;;
  --notes) variant=Notes ;;
  *) echo "Unknown build variant: $1" >&2; exit 1 ;;
esac
bundle="target/Steno$variant.app"
if [ -f "$bundle/Contents/MacOS/Steno" ] && /usr/sbin/lsof -t "$bundle/Contents/MacOS/Steno" >/dev/null; then
  echo "$bundle is running. Use a separate bundle to preserve the session." >&2
  exit 1
fi
mkdir -p "$bundle/Contents/MacOS"
/bin/cp mac/Info.plist "$bundle/Contents/"
if [ -n "$variant" ]; then
  suffix=$(printf '%s' "$variant" | tr '[:upper:]' '[:lower:]')
  plutil -replace CFBundleName -string "Steno $variant" "$bundle/Contents/Info.plist"
  plutil -replace CFBundleIdentifier -string "local.steno.$suffix" "$bundle/Contents/Info.plist"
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
mkdir -p "$bundle/Contents/Helpers"
cp target/debug/steno-mcp "$bundle/Contents/Helpers/steno-mcp"
/usr/bin/codesign --force --sign - "$bundle/Contents/Helpers/steno-mcp"
/usr/bin/codesign --force --sign - "$bundle"

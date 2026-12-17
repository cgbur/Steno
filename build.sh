#!/bin/bash
set -eu
cd "$(dirname "$0")"
if [[ $# != 0 ]]; then
  echo "Usage: ./build.sh  (pass --demo, --pair-demo or --mailbox-demo to the app)" >&2
  exit 1
fi
live="target/Steno.app"
check_idle() {
  if [[ -f "$live/Contents/MacOS/Steno" ]] && /usr/sbin/lsof -t "$live/Contents/MacOS/Steno" >/dev/null; then
    echo "Finish transcription and quit Steno before rebuilding." >&2
    exit 1
  fi
}
check_idle
./native.sh
cargo build --locked
stage=$(mktemp -d target/.build.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
bundle="$stage/Steno.app"
mkdir -p "$bundle/Contents/MacOS"
cp mac/Info.plist "$bundle/Contents/"
mkdir -p "$bundle/Contents/Resources"
bash tools/app-icon.sh "$bundle/Contents/Resources"
model=cohere-transcribe-2.0-nano-Q8_0.gguf
if [ ! -f "models/$model" ] || [ ! -f models/silero-vad-v6.2-F32.gguf ]; then ./model.sh; fi
cp models/silero-vad-v6.2-F32.gguf "models/$model" "$bundle/Contents/Resources/"
/usr/bin/swiftc -D STENO_EXAMPLES \
  -I target/transcribe.cpp/include target/asr/src/libtranscribe.a \
  target/asr/ggml/src/*.a \
  -lc++ -framework Accelerate -swift-version 5 -parse-as-library \
  -module-cache-path target/modules -import-objc-header mac/Bridge.h \
  mac/*.swift target/debug/libsteno_mac.a -o "$bundle/Contents/MacOS/Steno"
mkdir -p "$bundle/Contents/Helpers"
cp target/debug/steno-mcp "$bundle/Contents/Helpers/steno-mcp"
/usr/bin/codesign --force --sign - "$bundle/Contents/Helpers/steno-mcp"
/usr/bin/codesign --force --sign - "$bundle"

codesign --verify --deep --strict "$bundle"
check_idle
if [[ -e "$live" ]]; then mv "$live" "$stage/old.saved"; fi
if ! mv "$bundle" "$live"; then
  if [[ -e "$stage/old.saved" ]]; then
    trap - EXIT
    mv "$stage/old.saved" "$live"
  fi
  exit 1
fi

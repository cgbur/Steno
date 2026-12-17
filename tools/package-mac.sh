#!/bin/bash
# A local pilot never submits anything to Apple. Distribution requires explicit credentials.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -m) == arm64 ]] || { echo "Build on Apple silicon" >&2; exit 1; }
kind=Local
identity=-
pilot=false
if [[ "$#" -gt 0 && "$1" == "--pilot" ]]; then
  pilot=true
  kind=Pilot
  shift
fi
if [[ "$#" == 1 && "$1" == "--distribute" ]]; then
  kind=Notarized
  if $pilot; then kind=Pilot-Notarized; fi
  identity=${STENO_SIGNING_IDENTITY:?Set a Developer ID Application identity}
  [[ "$identity" == "Developer ID Application: "* ]] || exit 1
  : "${STENO_NOTARY_PROFILE:?Use a named notarytool Keychain profile}"
elif [[ "$#" != 0 ]]; then
  echo "Usage: tools/package-mac.sh [--pilot] [--distribute]" >&2
  exit 1
fi
export MACOSX_DEPLOYMENT_TARGET=15.0
export STENO_ASR_BUILD=target/asr-ship
export RUSTFLAGS="--remap-path-prefix=$HOME=/build"
export CFLAGS="-ffile-prefix-map=$HOME=/build"
export CXXFLAGS="$CFLAGS"
./native.sh
cargo build --release --locked -p steno-mac
model=cohere-transcribe-2.0-nano-Q8_0.gguf
vad=silero-vad-v6.2-F32.gguf
if [[ ! -f models/$model || ! -f models/$vad ]]; then ./model.sh; fi
shasum -a 256 -c - <<EOF
2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89  models/$model
0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6  models/$vad
EOF
mkdir -p target/dist
work="$(mktemp -d "$PWD/target/dist/.stage.XXXXXXXX")"
mounted=""
cleanup() {
  if [[ -n "$mounted" ]]; then hdiutil detach "$mounted" || return; fi
  rm -rf "$work"
}
trap cleanup EXIT
app="$work/volume/Steno.app"
contents="$app/Contents"
mkdir -p "$contents"/{MacOS,Helpers,Resources}
cp mac/Info.plist "$contents"
bash tools/app-icon.sh "$contents/Resources"
if $pilot; then
  # Keep the same device identity as the Desktop build. Copy only installed-app
  # configuration. Never import a credential directory or an owner invite.
  config="$HOME/Library/Application Support/Steno Pilot/Pilot.json"
  python3 tools/pilot_config.py "$config" "$contents/Resources/Pilot.json"
  plutil -insert CFBundleURLTypes -json '[{"CFBundleURLName":"local.steno.invitation","CFBundleURLSchemes":["steno"]}]' "$contents/Info.plist"
else
  plutil -replace CFBundleIdentifier -string local.steno.pilot "$contents/Info.plist"
fi
plutil -insert LSMinimumSystemVersion -string "$MACOSX_DEPLOYMENT_TARGET" "$contents/Info.plist"
cp "models/$model" "models/$vad" "$contents/Resources/"
python3 tools/notices.py >"$contents/Resources/ThirdPartyNotices.txt"
cp target/release/steno-mcp "$contents/Helpers/"
/usr/bin/swiftc -O -target arm64-apple-macosx15.0 \
  -I target/transcribe.cpp/include "$STENO_ASR_BUILD"/src/libtranscribe.a "$STENO_ASR_BUILD"/ggml/src/*.a \
  -lc++ -framework Accelerate -swift-version 5 -parse-as-library \
  -module-cache-path target/modules -import-objc-header mac/Bridge.h \
  mac/*.swift target/release/libsteno_mac.a -o "$contents/MacOS/Steno"
opts=(--force --sign "$identity" --options runtime)
if [[ "$identity" != - ]]; then opts+=(--timestamp); fi
for binary in "$contents/Helpers/steno-mcp" "$contents/MacOS/Steno"; do
  lipo -verify_arch arm64 "$binary"
  otool -l "$binary" | awk '/minos/ {seen=1; if ($2+0 > 15) exit 1} END {if (!seen) exit 1}'
  otool -L "$binary" | awk 'NR > 1 && $1 !~ /^\/(System\/Library|usr\/lib)\// {print $1; exit 1}'
  strip -x "$binary"
done
codesign "${opts[@]}" "$contents/Helpers/steno-mcp"
codesign "${opts[@]}" --entitlements mac/Audio.entitlements "$app"
codesign --verify --deep --strict "$app"
ln -s /Applications "$work/volume/Applications"
file="Steno-$kind-arm64.dmg"
disk="$work/$file"
hdiutil create -quiet -format UDZO -volname "Steno $kind" -srcfolder "$work/volume" "$disk"
if [[ "$identity" != - ]]; then
  codesign --sign "$identity" --timestamp "$disk"
  xcrun notarytool submit "$disk" --keychain-profile "$STENO_NOTARY_PROFILE" --wait
  xcrun stapler staple "$disk"
  xcrun stapler validate "$disk"
fi
hdiutil verify -quiet "$disk"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$work/check" "$disk"
mounted="$work/check"
codesign --verify --deep --strict "$mounted/Steno.app"
if $pilot; then
  cmp "$contents/Resources/Pilot.json" "$mounted/Steno.app/Contents/Resources/Pilot.json"
  STENO_PILOT_FILE=/dev/null "$mounted/Steno.app/Contents/MacOS/Steno" --check-pilot
else
  test ! -e "$mounted/Steno.app/Contents/Resources/Pilot.json"
fi
"$mounted/Steno.app/Contents/MacOS/Steno" --check-distribution --demo --pair-demo --mailbox-demo
"$mounted/Steno.app/Contents/MacOS/Steno" --check
"$mounted/Steno.app/Contents/MacOS/Steno" --check-pair
STENO_MCP_TEST_BIN="$mounted/Steno.app/Contents/Helpers/steno-mcp" cargo test --locked -p steno-mac --test agent
if [[ "$identity" != - ]]; then spctl -a -t execute -vv "$mounted/Steno.app"; fi
hdiutil detach -quiet "$mounted"
mounted=""
mv "$disk" "target/dist/$file"
(cd target/dist && shasum -a 256 "$file" > "$file.sha256" && shasum -a 256 -c "$file.sha256")
echo "Ready in target/dist/$file"

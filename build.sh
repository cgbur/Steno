#!/bin/bash
set -eu
cd "$(dirname "$0")"
cargo build --locked
bundle=target/Steno.app
mkdir -p "$bundle/Contents/MacOS"
/bin/cp mac/Info.plist "$bundle/Contents/"
/usr/bin/swiftc -swift-version 5 -parse-as-library -module-cache-path target/modules -import-objc-header mac/Bridge.h mac/*.swift target/debug/libsteno_mac.a -o "$bundle/Contents/MacOS/Steno"
/usr/bin/codesign --force --sign - "$bundle"

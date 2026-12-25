#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
contents=build/Sandbox/SquirrelPreview.app/Contents
mkdir -p "$contents"/{MacOS,Frameworks,Resources,SharedSupport}
cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.squirrel.preview</string>
<key>CFBundleExecutable</key><string>SquirrelPreview</string>
<key>CFBundleName</key><string>原字沙盒</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST
# Recompile on source changes. A dictionary-only edit just refreshes resources.
binary="$contents/MacOS/SquirrelPreview"
fingerprint=$(shasum -a 256 "$0" sources/*.swift sources/*.h lib/librime.1.dylib | shasum -a 256)
if [[ ! -x "$binary" || "$fingerprint" != "$(cat build/Sandbox/sources.sha 2>/dev/null || true)" ]]; then
  swiftc -I "$(xcrun --show-sdk-path)/System/Library/Frameworks/Tk.framework/Headers" -parse-as-library -enable-bare-slash-regex -D SQUIRREL_SANDBOX \
    -import-objc-header sources/Squirrel-Bridging-Header.h -I librime/dist/include \
    -F Frameworks -framework Sparkle lib/librime.1.dylib \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    sources/*.swift -o "$contents/MacOS/SquirrelPreview"
  printf '%s\n' "$fingerprint" > build/Sandbox/sources.sha
fi
cp -R lib/librime.1.dylib lib/rime-plugins Frameworks/Sparkle.framework "$contents/Frameworks/"
rsync -a --delete data/plum/ data/rime_ice/ data/opencc data/skins data/squirrel.yaml data/hanzi_metadata.json "$contents/SharedSupport/"

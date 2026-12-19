#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/../.."
app=build/finish/TransferQA.app
mkdir -p "$app/Contents/MacOS"
cat >"$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>TransferQA</string>
<key>CFBundleName</key><string>Wumi 转交校验</string>
<key>CFBundleIdentifier</key><string>com.kbwumin13.wumi.transferqa</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
swiftc scripts/acceptance/LocalTransfer.swift -o "$app/Contents/MacOS/TransferQA"
codesign -s - --force "$app"

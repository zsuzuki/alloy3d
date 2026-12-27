#!/bin/bash
# Copy only runtime resources into a new, standalone local app.
set -euo pipefail
root=$(cd "$1" && pwd)
app="$root/CrescentLight.app"
mkdir "$app"
contents="$app/Contents"
res="$contents/Resources"
mkdir -p "$contents/MacOS" "$res/shaders" "$res/net"
cp "$root/bin/CrescentLight" "$contents/MacOS/"
cp "$root/release/shaders/shaders.metallib" "$res/shaders/"
cp "$root/pack/"{*.glb,*.png,daylight.ibl,trees.bin} "$res/"
cp "$root/"{keys,dense}.bin "$res/"
cp -R "$root/net/"{probes.f16,Outfitter.mlmodelc} "$res/net/"
cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>CrescentLight</string>
    <key>CFBundleIdentifier</key><string>org.alloy3d.rivertown.outfitter</string>
    <key>CFBundleExecutable</key><string>CrescentLight</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
plutil -lint "$contents/Info.plist"

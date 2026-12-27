#!/bin/sh
# Build the demo's checkout app: `build.sh before|after OUT_DIR`. `before` is the source as it
# is, with the discount bug; `after` has the fix the scripted session makes (script.SANDBOX_FIX).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
app="$2/$1/Acme Checkout.app"
mkdir -p "$app/Contents/MacOS"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [ "$1" = after ]; then
    sed 's|var saved: Double { discount }|var saved: Double { subtotal * discount / 100 }|' "$here/Checkout.swift" > "$work/Checkout.swift"
else
    cp "$here/Checkout.swift" "$work/Checkout.swift"
fi
xcrun swiftc -parse-as-library -O "$work/Checkout.swift" -o "$app/Contents/MacOS/Checkout"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>example.acme.checkout</string>
<key>CFBundleName</key><string>Acme Checkout</string>
<key>CFBundleExecutable</key><string>Checkout</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app" 2>/dev/null
echo "$app"

#!/bin/sh
# Spike for native-app-plan.md step 4: can Pcode.app own its container and use
# Ghostty only as a prebuilt library plus a vendored Swift surface layer?
#
#   run.sh leaf   build and run Leaf.app: our own main and window around one
#                 Ghostty surface, compiled with swiftc alone (no Xcode project,
#                 no zig). Types a command, prints the screen, saves a PNG.
#   run.sh full   typecheck all of app/macos/PCode against the vendored surface
#                 layer and Stubs.swift, with the rest of upstream's Swift
#                 (AppDelegate, terminal controllers, other features) left out.
#
# Reads tmp/ghostty (a finished `make app` build: GhosttyKit.xcframework, the
# package modules in macos/build/ReleaseLocal, zig-out/share) and writes only
# under $OUT. Run it while no app build holds tmp/ghostty.building.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
G=$(cd "$repo/tmp/ghostty" && pwd -P)
OUT=${OUT:-${TMPDIR:-/tmp}/pcode-leaf-spike}
SDK=$(xcrun --show-sdk-path)
KIT=$G/macos/GhosttyKit.xcframework/macos-arm64
# Upstream files outside Sources/Ghostty and Sources/Helpers the surface layer needs.
EXTRA="Secure Input/SecureInput.swift
Secure Input/SecureInputOverlay.swift
QuickTerminal/QuickTerminalPosition.swift
QuickTerminal/QuickTerminalScreen.swift
QuickTerminal/QuickTerminalSize.swift
QuickTerminal/QuickTerminalSpaceBehavior.swift
Splits/SplitTree.swift
Splits/SplitView.swift
Splits/SplitView.Divider.swift"

# vendor <dest> <source tree's macos/Sources>
vendor() {
    rm -rf "$1"; mkdir -p "$1/Features"
    cp -R "$2/Ghostty" "$2/Helpers" "$1/"
    echo "$EXTRA" | while IFS= read -r f; do cp "$2/Features/$f" "$1/Features/"; done
}
flags="-wmo -enable-bare-slash-regex -swift-version 5 -target arm64-apple-macos15.0 -suppress-warnings"

case "${1:-}" in
leaf)
    W=$OUT/leaf; rm -rf "$W"; mkdir -p "$W/up" "$W/obj" "$W/Leaf.app/Contents/MacOS" "$W/Leaf.app/Contents/Resources"
    # Unpatched upstream: HEAD of the build tree is the locked commit.
    git -C "$G" archive HEAD macos/Sources | tar -x -C "$W/up"
    vendor "$W/vendor" "$W/up/macos/Sources"
    printf '#import "ObjCExceptionCatcher.h"\n#import "VibrantLayer.h"\n' > "$W/bridge.h"
    cd "$W"
    for m in vendor/Helpers/*.m; do
        xcrun clang -c -fobjc-arc -target arm64-apple-macos15.0 -isysroot "$SDK" -Ivendor/Helpers "$m" -o "obj/$(basename "$m" .m).o"
    done
    { find vendor -name '*.swift'; echo "$here/main.swift"; echo "$here/Stubs.swift"; } | sed 's/.*/"&"/' > files.txt
    xcrun swiftc $flags -Onone -sdk "$SDK" -I "$KIT/Headers" -import-objc-header bridge.h -Xcc -Ivendor/Helpers \
        -module-name Leaf @files.txt obj/*.o "$KIT/libghostty-internal.a" -lc++ -framework Carbon \
        -o Leaf.app/Contents/MacOS/Leaf
    cp -R "$G/zig-out/share/ghostty" "$G/zig-out/share/terminfo" Leaf.app/Contents/Resources/
    cat > Leaf.app/Contents/Info.plist <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Leaf</string>
<key>CFBundleIdentifier</key><string>com.pcode.leafspike</string>
<key>CFBundleName</key><string>Leaf</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
P
    codesign -s - -f Leaf.app >/dev/null 2>&1
    echo "built $W/Leaf.app ($(find vendor -name '*.swift' | wc -l | tr -d ' ') vendored files)"
    # With SPIKE_TYPE set the app stays in the background, types it, prints the screen and quits.
    SPIKE_SHOT="$W/shot.png" SPIKE_TYPE="${SPIKE_TYPE-echo leaf-\$TERM}" ./Leaf.app/Contents/MacOS/Leaf
    echo "screenshot: $W/shot.png"
    ;;
full)
    W=$OUT/full; rm -rf "$W"; mkdir -p "$W"
    # The build tree's working copy: upstream plus pcode's patches (PCodeHooks call sites).
    vendor "$W/vendor" "$G/macos/Sources"
    printf '#import "ObjCExceptionCatcher.h"\n#import "VibrantLayer.h"\n#import "PCodeVirtualDisplayBridge.h"\n' > "$W/bridge.h"
    B=$G/macos/build
    # Where Xcode checked the packages out, read from a generated module map.
    C=$(sed -n 's|^umbrella "\(.*/checkouts\)/.*|\1|p' "$B/GeneratedModuleMaps/TreeSitter.modulemap")
    cd "$W"
    { find vendor "$repo/app/macos/PCode" -name '*.swift'; echo "$here/Stubs.swift"; } | sed 's/.*/"&"/' > files.txt
    cc=""
    for m in "$B/GeneratedModuleMaps/TreeSitter.modulemap" "$B/GeneratedModuleMaps/Internal.modulemap" \
        "$C/swift-markdown/Sources/CAtomic/include/module.modulemap" "$C/swift-cmark/extensions/include/module.modulemap" \
        "$C/swift-cmark/src/include/module.modulemap" "$C/CodeEditTextView/Sources/CodeEditTextViewObjC/include/module.modulemap"; do
        cc="$cc -Xcc -fmodule-map-file=$m"
    done
    for i in swift-cmark/src/include swift-cmark/extensions/include swift-markdown/Sources/CAtomic/include \
        CodeEditTextView/Sources/CodeEditTextViewObjC/include; do
        cc="$cc -Xcc -I$C/$i"
    done
    status=0
    nice xcrun swiftc -typecheck $flags -sdk "$SDK" -I "$KIT/Headers" -I "$B/ReleaseLocal" -F "$B/ReleaseLocal" \
        -F "$B/ReleaseLocal/PackageFrameworks" $cc -import-objc-header bridge.h -Xcc -Ivendor/Helpers \
        -Xcc "-I$repo/app/macos/PCode" -module-name Ghostty @files.txt > typecheck.log 2>&1 || status=$?
    echo "typecheck exit $status: $(wc -l < files.txt | tr -d ' ') files, $(grep -cE '^[^ ].*: error:' typecheck.log || true) errors ($W/typecheck.log)"
    exit $status
    ;;
*)
    sed -n '2,15p' "$0"; exit 2 ;;
esac

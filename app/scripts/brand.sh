#!/bin/sh
# Turn a built Ghostty.app (copied to <app>) into Pcode.app in place: its own
# name, bundle ID and icon, so it installs beside stock Ghostty, then ad-hoc
# sign it. Shared by build.sh (local builds) and the app release workflow.
#
# Usage: app/scripts/brand.sh <app> [version]
#
# Env:
#   APP_NAME                 (default Pcode)
#   BUNDLE_ID                (default com.pcode.terminal)
#   CODESIGN_IDENTITY        (default "-" for local ad-hoc signing)
#   PCODE_HARDENED_RUNTIME   ("1" enables Hardened Runtime + entitlements +
#                             inside-out signing; automatically "1" when
#                             CODESIGN_IDENTITY != "-", else "0")
#   PCODE_ENTITLEMENTS       optional path to entitlements plist when
#                             Hardened Runtime is enabled
#   CODESIGN_TIMESTAMP       ("0" disables --timestamp for non-ad-hoc signing)
set -eu

app=$1
version=${2:-}
name="${APP_NAME:-Pcode}"
bundle_id="${BUNDLE_ID:-com.pcode.terminal}"
here=$(cd "$(dirname "$0")/.." && pwd)
plist="$app/Contents/Info.plist"
pb() { /usr/libexec/PlistBuddy -c "$1" "$plist"; }

pb "Set :CFBundleIdentifier $bundle_id"
pb "Set :CFBundleName $name"
pb "Set :CFBundleDisplayName $name" 2>/dev/null || pb "Add :CFBundleDisplayName string $name"
if [ -n "$version" ]; then
    pb "Set :CFBundleShortVersionString $version"
    pb "Set :CFBundleVersion $version"
fi
# Sparkle's feeds are upstream Ghostty's; keep automatic checks off for good
# (the AppDelegate patch points checkForUpdates at Homebrew instead).
pb "Set :SUEnableAutomaticChecks false" 2>/dev/null || pb "Add :SUEnableAutomaticChecks bool false"

# Upstream's "New Ghostty Tab/Window Here" Finder services open stock Ghostty windows.
pb "Delete :NSServices" 2>/dev/null || true

# Default web browser: System Settings only lists an app that claims the
# http/https schemes *and* HTML documents. The HTML type ranks Alternate so it
# doesn't take .html files until the user picks Pcode as default browser; then
# PCodeAppHooksImpl.openDocument passes them on to the next browser.
# PCodeSystemURLHandler receives the links. Test builds with their own
# BUNDLE_ID declare these too, so they and the real app see each other as
# "another browser". Appended (not replaced) so upstream entries survive;
# skipped when already present so rerunning on the same bundle is harmless.
array_count() { plutil -extract "$1" raw "$plist" 2>/dev/null || echo; }
if ! plutil -p "$plist" | grep -q '"https"'; then
    n=$(array_count CFBundleURLTypes)
    [ -n "$n" ] || { pb "Add :CFBundleURLTypes array"; n=0; }
    pb "Add :CFBundleURLTypes:$n dict"
    pb "Add :CFBundleURLTypes:$n:CFBundleURLName string Web site URL"
    pb "Add :CFBundleURLTypes:$n:CFBundleTypeRole string Viewer"
    pb "Add :CFBundleURLTypes:$n:CFBundleURLSchemes array"
    pb "Add :CFBundleURLTypes:$n:CFBundleURLSchemes:0 string http"
    pb "Add :CFBundleURLTypes:$n:CFBundleURLSchemes:1 string https"
fi
# pcode://space/<name> (PCodeSystemURLHandler) lets global hotkey tools open a
# workspace space. Only the release bundle ID claims it: LaunchServices picks
# an arbitrary claimant, so a dev or test build would otherwise steal it.
# Searched within the URL types only: the bundle name is often "pcode" too.
if [ "$bundle_id" = com.pcode.terminal ] &&
    ! plutil -extract CFBundleURLTypes json -o - "$plist" 2>/dev/null | grep -q '"pcode"'; then
    n=$(array_count CFBundleURLTypes)
    [ -n "$n" ] || { pb "Add :CFBundleURLTypes array"; n=0; }
    pb "Add :CFBundleURLTypes:$n dict"
    pb "Add :CFBundleURLTypes:$n:CFBundleURLName string Pcode app URL"
    pb "Add :CFBundleURLTypes:$n:CFBundleTypeRole string Viewer"
    pb "Add :CFBundleURLTypes:$n:CFBundleURLSchemes array"
    pb "Add :CFBundleURLTypes:$n:CFBundleURLSchemes:0 string pcode"
fi
# PCodeFolderOrdering.dragType: the payload of a sidebar project drag. AppKit
# only matches a drop against a type LaunchServices knows, so without this the
# drag starts but no folder accepts it and it snaps back.
if ! plutil -p "$plist" | grep -q '"com.pcode.sidebar-folder"'; then
    n=$(array_count UTExportedTypeDeclarations)
    [ -n "$n" ] || { pb "Add :UTExportedTypeDeclarations array"; n=0; }
    pb "Add :UTExportedTypeDeclarations:$n dict"
    pb "Add :UTExportedTypeDeclarations:$n:UTTypeIdentifier string com.pcode.sidebar-folder"
    pb "Add :UTExportedTypeDeclarations:$n:UTTypeDescription string Pcode sidebar project"
    pb "Add :UTExportedTypeDeclarations:$n:UTTypeConformsTo array"
    pb "Add :UTExportedTypeDeclarations:$n:UTTypeConformsTo:0 string public.data"
fi
if ! plutil -p "$plist" | grep -q '"public.html"'; then
    n=$(array_count CFBundleDocumentTypes)
    [ -n "$n" ] || { pb "Add :CFBundleDocumentTypes array"; n=0; }
    pb "Add :CFBundleDocumentTypes:$n dict"
    pb "Add :CFBundleDocumentTypes:$n:CFBundleTypeName string HTML document"
    pb "Add :CFBundleDocumentTypes:$n:CFBundleTypeRole string Viewer"
    pb "Add :CFBundleDocumentTypes:$n:LSHandlerRank string Alternate"
    pb "Add :CFBundleDocumentTypes:$n:LSItemContentTypes array"
    pb "Add :CFBundleDocumentTypes:$n:LSItemContentTypes:0 string public.html"
    pb "Add :CFBundleDocumentTypes:$n:LSItemContentTypes:1 string public.xhtml"
fi

# macOS shows these in its camera/microphone consent prompt. Upstream's text blames
# "a program running within Ghostty"; in Pcode the askers are dictation and Browser pages (Meet, Zoom).
camera_usage="$name or a page in its browser would like to use your camera."
mic_usage="$name uses your microphone for dictation, and pages in its browser may ask to use it too."
pb "Set :NSCameraUsageDescription $camera_usage" 2>/dev/null || pb "Add :NSCameraUsageDescription string $camera_usage"
pb "Set :NSMicrophoneUsageDescription $mic_usage" 2>/dev/null || pb "Add :NSMicrophoneUsageDescription string $mic_usage"
speech_usage="$name transcribes your dictation on this Mac."
pb "Set :NSSpeechRecognitionUsageDescription $speech_usage" 2>/dev/null || pb "Add :NSSpeechRecognitionUsageDescription string $speech_usage"
# A page's navigator.geolocation needs Pcode's own Location Services access too.
location_usage="$name or a page in its browser would like to use your location."
pb "Set :NSLocationUsageDescription $location_usage" 2>/dev/null || pb "Add :NSLocationUsageDescription string $location_usage"
pb "Set :NSLocationWhenInUseUsageDescription $location_usage" 2>/dev/null || pb "Add :NSLocationWhenInUseUsageDescription string $location_usage"

# Allow plain http:// pages inside WebKit browser tabs without weakening ATS
# for the app's own URLSession traffic.
pb "Add :NSAppTransportSecurity dict" 2>/dev/null || true
pb "Set :NSAppTransportSecurity:NSAllowsArbitraryLoadsInWebContent true" 2>/dev/null \
    || pb "Add :NSAppTransportSecurity:NSAllowsArbitraryLoadsInWebContent bool true"

# Icon. CFBundleIconName selects Ghostty's Icon Composer asset in Assets.car,
# which beats any .icns, so drop it. The dock tile plugin repaints Ghostty's
# icon on pre-Tahoe macOS (and only serves the `macos-icon` option), so drop
# that too.
icns="$here/icon/AppIcon.icns"
if [ -f "$icns" ]; then
    cp "$icns" "$app/Contents/Resources/Pcode.icns"
    pb "Delete :CFBundleIconName" 2>/dev/null || true
    pb "Set :CFBundleIconFile Pcode"
    rm -rf "$app/Contents/PlugIns/DockTilePlugin.plugin"
    rmdir "$app/Contents/PlugIns" 2>/dev/null || true
    pb "Delete :NSDockTilePlugIn" 2>/dev/null || true
else
    echo "warning: $icns missing; keeping Ghostty's icon" >&2
fi

# Bundled fonts (e.g. JetBrains Mono) for app-owned SwiftUI typography.
fonts_dir="$here/fonts"
if [ -d "$fonts_dir" ]; then
    has_fonts=0
    for f in "$fonts_dir"/*.ttf "$fonts_dir"/*.otf; do
        if [ -f "$f" ]; then
            has_fonts=1
            break
        fi
    done
    if [ "$has_fonts" = 1 ]; then
        rm -rf "$app/Contents/Resources/Fonts"
        mkdir -p "$app/Contents/Resources/Fonts"
        for f in "$fonts_dir"/*.ttf "$fonts_dir"/*.otf; do
            [ -f "$f" ] && cp "$f" "$app/Contents/Resources/Fonts/"
        done
        [ -f "$fonts_dir/OFL.txt" ] && cp "$fonts_dir/OFL.txt" "$app/Contents/Resources/Fonts/"
        pb "Set :ATSApplicationFontsPath Fonts" 2>/dev/null || pb "Add :ATSApplicationFontsPath string Fonts"
    fi
fi

# Bundled resources (e.g. prism-bundle.js for syntax highlighting).
resources_dir="$here/resources"
if [ -d "$resources_dir" ]; then
    for f in "$resources_dir"/*; do
        [ -f "$f" ] && cp "$f" "$app/Contents/Resources/"
    done
fi

identity="${CODESIGN_IDENTITY:--}"
if [ -n "${PCODE_HARDENED_RUNTIME:-}" ]; then
    hardened_runtime="$PCODE_HARDENED_RUNTIME"
elif [ "$identity" != "-" ]; then
    hardened_runtime=1
else
    hardened_runtime=0
fi

if [ "$hardened_runtime" = "1" ]; then
    tmp_entitlements=""
    cleanup_entitlements() {
        [ -n "$tmp_entitlements" ] && rm -f "$tmp_entitlements"
    }
    trap cleanup_entitlements EXIT

    if [ -n "${PCODE_ENTITLEMENTS:-}" ]; then
        entitlements="$PCODE_ENTITLEMENTS"
    else
        entitlements="$here/macos/PCodeRelease.entitlements"
        if [ "$identity" = "-" ]; then
            # Ad-hoc binaries carry no Team ID, so Hardened Runtime requires
            # disable-library-validation to load bundled frameworks (Sparkle).
            # Real certificate builds use PCodeRelease.entitlements directly
            # with library validation enabled.
            tmp_entitlements=$(mktemp "${TMPDIR:-/tmp}/pcode-entitlements.XXXXXX")
            cp "$entitlements" "$tmp_entitlements"
            /usr/libexec/PlistBuddy -c "Add :com.apple.security.cs.disable-library-validation bool true" "$tmp_entitlements" >/dev/null
            entitlements="$tmp_entitlements"
        fi
    fi

    if [ ! -f "$entitlements" ]; then
        echo "error: entitlements file not found: $entitlements" >&2
        exit 1
    fi

    timestamp_flag=""
    if [ "$identity" != "-" ] && [ "${CODESIGN_TIMESTAMP:-1}" != "0" ]; then
        timestamp_flag="--timestamp"
    fi

    sign_nested() {
        if [ -n "$timestamp_flag" ]; then
            codesign --force --options runtime "$timestamp_flag" --sign "$identity" "$1" >/dev/null
        else
            codesign --force --options runtime --sign "$identity" "$1" >/dev/null
        fi
    }

    sort_deepest_first() {
        awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
    }

    # Sign nested binaries and bundles inside out rather than relying on --deep.
    find "$app/Contents" -type f \( -name '*.dylib' -o -name '*.so' \) | sort_deepest_first | while IFS= read -r item; do
        [ -n "$item" ] && sign_nested "$item"
    done
    find "$app/Contents" -type d -name '*.xpc' | sort_deepest_first | while IFS= read -r item; do
        [ -n "$item" ] && sign_nested "$item"
    done
    find "$app/Contents" -type d \( -name '*.appex' -o -name '*.plugin' \) | sort_deepest_first | while IFS= read -r item; do
        [ -n "$item" ] && sign_nested "$item"
    done
    find "$app/Contents" -type d -name '*.app' | sort_deepest_first | while IFS= read -r item; do
        [ -n "$item" ] && sign_nested "$item"
    done
    for helper_dir in "$app/Contents/Frameworks" "$app/Contents/Helpers" "$app/Contents/Library"; do
        [ -d "$helper_dir" ] || continue
        find "$helper_dir" -type f -perm +111 | sort_deepest_first | while IFS= read -r bin; do
            [ -n "$bin" ] || continue
            case "$bin" in
                *.app/*|*.xpc/*|*.appex/*|*.plugin/*|*.dylib|*.so) continue ;;
            esac
            case "$(file -b "$bin")" in
                *Mach-O*executable*) sign_nested "$bin" ;;
            esac
        done
    done
    find "$app/Contents" -type d -name '*.framework' | sort_deepest_first | while IFS= read -r item; do
        [ -n "$item" ] && sign_nested "$item"
    done

    if [ -n "$timestamp_flag" ]; then
        codesign --force --options runtime "$timestamp_flag" --entitlements "$entitlements" --sign "$identity" "$app" >/dev/null
    else
        codesign --force --options runtime --entitlements "$entitlements" --sign "$identity" "$app" >/dev/null
    fi
else
    # Default local build: plain ad-hoc signing without Hardened Runtime so
    # local `make app` requires zero certificates and keeps lldb debugging open.
    codesign --force --deep --sign - "$app" >/dev/null 2>&1
fi
codesign --verify --deep --strict "$app"

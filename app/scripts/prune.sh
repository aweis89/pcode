#!/bin/sh
# Delete every installed pcode app bundle under builds/ except the
# one builds/current points at, and any bundle a running terminal was started
# from (quit it first to prune that one too). Each pruned bundle is also
# unregistered from LaunchServices, so the bundle ID they share resolves to
# the current build. build.sh runs this after every install; bundles are
# rebuildable output, so they are deleted rather than trashed (a Trash full of
# ~300 MB bundles filled the disk).
#
# Usage:
#   app/scripts/prune.sh            # prune
#   app/scripts/prune.sh --dry-run  # only say what would go
set -eu

cd -P "$(dirname "$0")/../../builds" 2>/dev/null || { echo "no builds/ yet"; exit 0; }

dry=false
[ "${1:-}" = "--dry-run" ] && dry=true

lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
keep=$(readlink current 2>/dev/null || true)
# A terminal started through the current symlink hides which bundle it runs
# (current may have moved on since), so leave everything alone.
if pgrep -a -f "$PWD/current/Contents/MacOS/" >/dev/null 2>&1; then
    echo "skip: a terminal runs via builds/current; quit it (or launch with 'open') to prune"
    exit 0
fi
pruned=0

for app in pcode-*.app; do
    [ -d "$app" ] || continue
    if [ "$app" = "$keep" ]; then
        echo "keep   $app (current)"
        continue
    fi
    # -a: macOS pgrep skips its own ancestors, and `make app` usually runs
    # inside the very terminal this would otherwise delete.
    if pgrep -a -f "$PWD/$app/Contents/MacOS/" >/dev/null 2>&1; then
        echo "keep   $app (running; quit it to prune)"
        continue
    fi
    echo "prune  $app"
    pruned=$((pruned + 1))
    $dry && continue
    "$lsregister" -u "$PWD/$app" >/dev/null 2>&1 || true
    rm -rf "$app"
done

$dry && echo "(dry run: $pruned to prune)" || echo "pruned $pruned"

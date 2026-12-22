#!/bin/sh
# Delete every installed pcode app bundle under builds/ except the
# one builds/current points at, and any bundle a running terminal was started
# from (quit it first to prune that one too). Each pruned bundle is also
# unregistered from LaunchServices, so the bundle ID they share resolves to
# the current build. Bundles are rebuildable output, so they are deleted rather
# than trashed (a Trash full of ~200 MB bundles filled the disk).
#
# Removing a registered app, with or without unregistering it, makes macOS
# rebuild its Shortcuts index: siriactionsd holds a core for about two minutes.
# Removals made together share one rebuild, so build.sh passes --over after each
# install and the bundles go in batches.
#
# Usage:
#   app/scripts/prune.sh            # prune
#   app/scripts/prune.sh --dry-run  # only say what would go
#   app/scripts/prune.sh --over 10  # prune only when more than 10 would go
set -eu

dry=false
over=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run) dry=true; shift ;;
        --over) over=${2:?--over needs a number}; shift 2 ;;
        *) echo "usage: prune.sh [--dry-run] [--over <count>]" >&2; exit 2 ;;
    esac
done
case "$over" in
    *[!0-9]*) echo "error: --over needs a number, not $over" >&2; exit 2 ;;
esac

cd -P "$(dirname "$0")/../../builds" 2>/dev/null || { echo "no builds/ yet"; exit 0; }

lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
keep=$(readlink current 2>/dev/null || true)
# A terminal started through the current symlink hides which bundle it runs
# (current may have moved on since), so leave everything alone.
if pgrep -a -f "$PWD/current/Contents/MacOS/" >/dev/null 2>&1; then
    echo "skip: a terminal runs via builds/current; quit it (or launch with 'open') to prune"
    exit 0
fi

set --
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
    set -- "$@" "$app"
done

if [ "$#" -le "$over" ]; then
    echo "nothing pruned: $# old bundles, limit $over"
    exit 0
fi
for app in "$@"; do
    echo "prune  $app"
    $dry && continue
    "$lsregister" -u "$PWD/$app" >/dev/null 2>&1 || true
    rm -rf "$app"
done

$dry && echo "(dry run: $# to prune)" || echo "pruned $#"

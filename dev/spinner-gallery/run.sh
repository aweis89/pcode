#!/bin/sh
# Build and open the activity-indicator gallery: the status strip's morphing
# spinner styles, compiled from the app's own sources, next to a few candidates
# that only exist here.
#
#   dev/spinner-gallery/run.sh                 open the gallery window
#   dev/spinner-gallery/run.sh --sheet DIR     write contact-sheet PNGs instead
#                              [--light] [--t SECONDS]
#   dev/spinner-gallery/run.sh --snapshot PNG  write a picture of the window and quit
set -eu

# CDPATH would make `cd` print the directory and corrupt these.
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo=$(CDPATH='' cd -- "$here/../.." && pwd)
# One build directory per checkout, so worktrees don't run each other's binary.
out=${TMPDIR:-/tmp}/pcode-spinner-gallery-$(printf '%s' "$here" | cksum | cut -d' ' -f1)
mkdir -p "$out"

swiftc -O -swift-version 5 -parse-as-library \
    -framework AppKit -framework QuartzCore -framework SwiftUI \
    "$repo/app/macos/Sources/AnimationLifecycle.swift" \
    "$repo/app/macos/Sources/ActivitySpinner.swift" \
    "$repo/app/macos/Sources/DisplayScale.swift" \
    "$repo/app/macos/Sources/CanvasSpinners.swift" \
    "$repo/app/macos/Sources/LogoSpinners.swift" \
    "$here"/*.swift \
    -o "$out/spinner-gallery"

exec "$out/spinner-gallery" "$@"

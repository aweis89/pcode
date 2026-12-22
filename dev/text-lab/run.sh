#!/bin/sh
# Build and open the Text Lab: a playground for how streamed text could look.
# Layout is TextKit 2, as in the app; every glyph is then drawn by Metal, so
# each letter can move, blur, burn or glow on its own.
#
#   dev/text-lab/run.sh [--style NAME] [--compare]   open the window
#       --background   don't take focus      --stats   print frame timing
#
# Pictures instead of a window:
#   dev/text-lab/run.sh --sheet PNG [--t SECONDS]    every style in one image
#   dev/text-lab/run.sh --shot PNG --style NAME      one style
#   dev/text-lab/run.sh --window PNG [--compare]     the whole window
#   dev/text-lab/run.sh --panel PNG                  all of the controls
set -eu

# CDPATH would make `cd` print the directory and corrupt these.
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo=$(CDPATH='' cd -- "$here/../.." && pwd)
# One build directory per checkout, so worktrees don't run each other's binary.
out=${TMPDIR:-/tmp}/pcode-text-lab-$(printf '%s' "$here" | cksum | cut -d' ' -f1)
mkdir -p "$out"

# Shaders are compiled at launch, so only Swift changes need a build. Build beside
# the binary and swap it in, so a failed or interrupted build is never run.
if [ ! -x "$out/text-lab" ] || [ -n "$(find "$here" -name '*.swift' -newer "$out/text-lab")" ]; then
    echo "building..." >&2
    xcrun swiftc -O -swift-version 5 -parse-as-library \
        -framework AppKit -framework MetalKit -framework MetalPerformanceShaders -framework SwiftUI \
        "$here"/*.swift -o "$out/text-lab.new"
    mv "$out/text-lab.new" "$out/text-lab"
fi

TEXT_LAB_SHADERS="$here/Shaders.metal" TEXT_LAB_FONTS="$repo/app/fonts" exec "$out/text-lab" "$@"

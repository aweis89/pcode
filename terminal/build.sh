#!/bin/sh
# Build Glide.app: upstream Ghostty at terminal/ghostty.lock plus
# terminal/patches, a plain terminal that can scroll and reveal by pixels.
# See dev/smooth-terminal.md.
#
# usage: terminal/build.sh [output dir]     (default: tmp/glide)
#
# Env:
#   GLIDE_SRC         build this Ghostty checkout as it is, for working on the
#                     patches (no fetch, reset or patching)
#   PCODE_BUILD_JOBS  max zig jobs (default 4)
set -eu
cd "$(dirname "$0")/.."
repo=$(pwd)
mkdir -p "${1:-tmp/glide}"
out=$(cd -P "${1:-tmp/glide}" && pwd)

# The checkout and zig's cache are shared by every worktree (tmp/ is).
lockdir="$repo/tmp/glide.building"
mkdir -p tmp
while ! mkdir "$lockdir" 2>/dev/null; do
    holder=$(cat "$lockdir/pid" 2>/dev/null || true)
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
        rm -rf "$lockdir"
        continue
    fi
    echo "waiting for another Glide build (pid ${holder:-?}; if none is running, remove $lockdir)..." >&2
    sleep 5
done
echo $$ > "$lockdir/pid"
trap 'rm -rf "$lockdir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

lock=$(tr -d '[:space:]' < terminal/ghostty.lock)

if [ -n "${GLIDE_SRC:-}" ]; then
    src=$(cd -P "$GLIDE_SRC" && pwd)
else
    src=$(cd -P tmp && pwd)/glide-src
    if [ ! -d "$src/.git" ]; then
        git clone --quiet --filter=blob:none --no-checkout https://github.com/ghostty-org/ghostty.git "$src"
    fi
    git -C "$src" cat-file -e "$lock^{commit}" 2>/dev/null || git -C "$src" fetch --quiet origin "$lock"
    git -C "$src" checkout --quiet --force --detach "$lock"
    # Ignored build output and zig's cache stay, so a patch change rebuilds incrementally.
    git -C "$src" clean -fdq
    for patch in "$repo"/terminal/patches/*.patch; do
        git -C "$src" apply --index "$patch"
    done
fi

cd "$src"
# Fetched up front: a lazy fetch that fails mid-build hides its error.
zig build --fetch=all
nice -n 10 zig build -Doptimize=ReleaseFast -Dxcframework-target=native -j"${PCODE_BUILD_JOBS:-4}"

app="$out/Glide.app"
rm -rf "$app"
cp -R macos/build/ReleaseLocal/Ghostty.app "$app"
plutil -replace CFBundleName -string Glide "$app/Contents/Info.plist"
# The plist edit broke the signature; keep the entitlements it was built with.
codesign --force --sign - --options runtime --preserve-metadata=entitlements "$app"
echo "built $app"

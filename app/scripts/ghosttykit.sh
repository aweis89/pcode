#!/bin/sh
# Make GhosttyKit for Pcode.app and link it as app/macos/GhosttyKit.
#
# GhosttyKit is libghostty built by zig from upstream Ghostty at
# app/ghostty.lock with the Zig and shell-integration patches in
# app/ghostty/patches applied:
#   GhosttyKit/GhosttyKit.xcframework   the static library and ghostty.h
#   GhosttyKit/share/ghostty            themes and shell integration
#   GhosttyKit/share/terminfo           the xterm-ghostty entry
# Pcode.xcodeproj links the first and bundles the other two. Ghostty's Swift
# is not used from here: the parts Pcode needs are vendored in app/macos/Ghostty.
#
# Builds are cached in tmp/ghosttykit/<key>, keyed by the lock, the patches,
# zig's version and flags, so a Swift build never runs zig unless one of those
# changed. tmp/ is shared by every worktree, so one build serves them all;
# concurrent builds of a missing key wait on tmp/ghosttykit.building.
#
# Env:
#   GHOSTTY_SRC      build this Ghostty checkout as it is (no fetch, reset or
#                    patching, never cached): for working on the patches
#   GHOSTTY_URL      where to fetch the locked commit (default: upstream)
#   GHOSTTY_VERSION  passed to zig as -Dversion-string
#   ZIG_FLAGS        extra zig build flags (-Dxcframework-target=native unless
#                    they set a target)
#   PCODE_BUILD_JOBS max zig jobs (default min(4, max(2, ncpu/2)) locally)
#   PCODE_NO_WAIT    "1" to fail instead of waiting for another build
set -eu
cd "$(dirname "$0")/../.."
repo=$(pwd)
lock=$(tr -d '[:space:]' < app/ghostty.lock)
url="${GHOSTTY_URL:-https://github.com/ghostty-org/ghostty.git}"
link=app/macos/GhosttyKit

if ! command -v zig >/dev/null 2>&1; then
    zig_version=none
else
    zig_version=$(zig version)
fi

target_flag="-Dxcframework-target=native"
case " ${ZIG_FLAGS:-} " in *" -Dxcframework-target="*) target_flag="" ;; esac

if [ -n "${PCODE_BUILD_JOBS+x}" ]; then
    jobs=$PCODE_BUILD_JOBS
elif [ -n "${CI:-}${GITHUB_ACTIONS:-}" ]; then
    jobs=""
else
    ncpu=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)
    jobs=$((ncpu / 2))
    [ "$jobs" -lt 2 ] && jobs=2
    [ "$jobs" -gt 4 ] && jobs=4
fi
[ "$jobs" = 0 ] && jobs=""

zig_build() {
    if [ "$zig_version" = none ]; then
        echo "error: zig not found; install it (brew install zig) or put it on PATH" >&2
        exit 2
    fi
    # Fetch every package up front: when a lazily fetched one fails mid-build,
    # zig reports nothing and segfaults; a separate fetch shows the real error.
    (cd "$1" && zig build --fetch=all)
    # shellcheck disable=SC2086
    (cd "$1" && nice -n 10 zig build \
        -Doptimize=ReleaseFast \
        -Demit-macos-app=false \
        ${jobs:+-j"$jobs"} \
        ${GHOSTTY_VERSION:+-Dversion-string="$GHOSTTY_VERSION"} \
        $target_flag \
        ${ZIG_FLAGS:-})
}

# assemble <ghostty checkout> <dest>: copy zig's outputs into dest atomically.
assemble() {
    rm -rf "$2.tmp"
    mkdir -p "$2.tmp/share"
    cp -R "$1/macos/GhosttyKit.xcframework" "$2.tmp/"
    cp -R "$1/zig-out/share/ghostty" "$1/zig-out/share/terminfo" "$2.tmp/share/"
    rm -rf "$2"
    mv "$2.tmp" "$2"
}

point_link() {
    [ "$(readlink "$link" 2>/dev/null || true)" != "$1" ] || return 0
    rm -f "$link"
    ln -s "$1" "$link"
    echo "$link -> $1"
}

if [ -n "${GHOSTTY_SRC:-}" ]; then
    src=$(cd -P "$GHOSTTY_SRC" && pwd)
    zig_build "$src"
    assemble "$src" "$src/.pcode-ghosttykit"
    point_link "$src/.pcode-ghosttykit"
    exit 0
fi

key=$({
    printf 'lock=%s\nzig=%s\nflags=%s %s\nversion=%s\narch=%s\n' \
        "$lock" "$zig_version" "$target_flag" "${ZIG_FLAGS:-}" "${GHOSTTY_VERSION:-}" "$(uname -m)"
    for patch in app/ghostty/patches/*.patch; do
        [ -f "$patch" ] && shasum -a 256 < "$patch"
    done
} | shasum -a 256 | cut -c1-16)

mkdir -p tmp/ghosttykit
cache=$(cd -P tmp/ghosttykit && pwd)
dest="$cache/$key"
if [ -d "$dest/GhosttyKit.xcframework" ]; then
    touch "$dest"
    point_link "$dest"
    exit 0
fi

# One build at a time: the source checkout and zig's cache are shared.
lockdir="$cache/../ghosttykit.building"
waited=0
while ! mkdir "$lockdir" 2>/dev/null; do
    holder=$(cat "$lockdir/pid" 2>/dev/null || true)
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
        echo "reclaiming GhosttyKit build lock from dead pid $holder" >&2
        rm -rf "$lockdir"
        continue
    fi
    if [ -z "$holder" ] && [ -z "$(find "$lockdir" -maxdepth 0 -mmin -1 2>/dev/null)" ]; then
        echo "reclaiming GhosttyKit build lock with no pid" >&2
        rm -rf "$lockdir"
        continue
    fi
    if [ "${PCODE_NO_WAIT:-0}" = 1 ]; then
        echo "error: another GhosttyKit build holds $lockdir (pid ${holder:-?})" >&2
        exit 1
    fi
    [ "$waited" = 0 ] && echo "waiting for another GhosttyKit build (pid ${holder:-?})..." >&2
    sleep 2
    waited=$((waited + 2))
done
echo $$ > "$lockdir/pid"
trap 'rm -rf "$lockdir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Another build may have made it while this one waited.
if [ -d "$dest/GhosttyKit.xcframework" ]; then
    point_link "$dest"
    exit 0
fi

src="$cache/../ghosttykit-src"
if [ ! -d "$src/.git" ]; then
    git clone --quiet --filter=blob:none --no-checkout "$url" "$src"
fi
src=$(cd -P "$src" && pwd)
git -C "$src" remote set-url origin "$url"
git -C "$src" cat-file -e "$lock^{commit}" 2>/dev/null || git -C "$src" fetch --quiet origin "$lock"
git -C "$src" checkout --quiet --force --detach "$lock"
# Ignored build output and zig's cache stay, so a patch change rebuilds incrementally.
git -C "$src" clean -fdq
for patch in app/ghostty/patches/*.patch; do
    [ -f "$patch" ] || continue
    if ! git -C "$src" apply --index "$repo/$patch"; then
        echo "error: $patch does not apply to $lock; see dev/ghostty-app-plan.md (Building Ghostty from source)" >&2
        exit 1
    fi
done

echo "building GhosttyKit $key (upstream $lock)"
zig_build "$src"
assemble "$src" "$dest"

# Keep the three most recently used builds, and any used in the last week
# (another worktree's GhosttyKit link may point at it).
# shellcheck disable=SC2012
ls -1t "$cache" | grep -v '\.tmp$' | tail -n +4 | while IFS= read -r old; do
    [ -n "$(find "$cache/$old" -maxdepth 0 -mtime -7 2>/dev/null)" ] && continue
    rm -rf "${cache:?}/$old"
done

point_link "$dest"

#!/bin/sh
# Build Pcode.app: upstream Ghostty at the commit in app/ghostty.lock, with
# pcode's patches (app/ghostty/patches) applied and pcode's Swift copied in,
# then install it as builds/current.
#
# The patches are kept small: the `pcode;` APC handed to the app as an action,
# a few Zig fixes, and upstream Swift call sites into PCodeHooks. Everything
# else is pcode's own and copied into the checkout:
#   app/macos/PCode   -> macos/Sources/Features/PCode  (app code, PCodeHooks,
#                                                      the debug socket)
#   app/macos/Tests   -> macos/Tests/Features/PCode
#   app/macos/Deps    -> macos/PCodeDeps  (Swift package with every library)
#   app/macos/Deps/Package.resolved -> the Xcode workspace's package pins
#
# Usage:
#   app/scripts/build.sh               # build and install (main checkout only)
#   app/scripts/build.sh --out X.app   # build, then copy and brand it as X.app
#   app/scripts/build.sh --no-install  # build only (a compile check)
#
# --out is for test builds and CI: tmp/ghostty is shared, so copy a build out
# with this rather than afterwards, when another session's may have replaced it.
#
# Env:
#   APP_NAME, BUNDLE_ID  the bundle's name and ID (brand.sh): a test build
#                    needs its own ID to stay apart from the real app
#   APP_VERSION      the bundle's version, with --out
#   CODESIGN_IDENTITY        signing identity forwarded to brand.sh (default "-")
#   PCODE_HARDENED_RUNTIME   "1" to enable Hardened Runtime + entitlements in
#                    brand.sh (automatic when CODESIGN_IDENTITY != "-")
#   PCODE_ENTITLEMENTS       optional entitlements plist forwarded to brand.sh
#   GHOSTTY_SRC      build in this Ghostty checkout as it is, patches already
#                    applied (no fetch, reset or patching; pcode's Swift is
#                    still copied in): for working on the patches themselves
#   GHOSTTY_URL      where to fetch the locked commit (default: upstream)
#   GHOSTTY_VERSION  passed to zig as -Dversion-string
#   ZIG_FLAGS        extra zig build flags
#
# Launch: open builds/current (or make app-restart)
set -eu

caller=$(pwd)
cd "$(dirname "$0")/../.."
repo=$(pwd)

install=1
out=""
case "${1:-}" in
    --no-install) install=0 ;;
    --out)
        install=0
        out=${2:?usage: build.sh --out <path>.app}
        # It is replaced whole (rm -rf), so only ever a bundle path.
        case "$out" in *.app) ;; *) echo "error: --out takes a <path>.app" >&2; exit 2 ;; esac
        case "$out" in /*) ;; *) out="$caller/$out" ;; esac
        ;;
    "") ;;
    *) echo "usage: build.sh [--no-install | --out <path>.app]" >&2; exit 2 ;;
esac

# Installing from a worktree would ship that branch's Swift as builds/current,
# which the next install from the main checkout silently replaces.
if [ "$install" = 1 ] && [ "$(git rev-parse --git-dir)" != "$(git rev-parse --git-common-dir)" ]; then
    echo "error: install from the main checkout; in a worktree use --no-install" >&2
    exit 1
fi

lock=$(tr -d '[:space:]' < app/ghostty.lock)
url="${GHOSTTY_URL:-https://github.com/ghostty-org/ghostty.git}"

if [ -n "${GHOSTTY_SRC:-}" ]; then
    case "$GHOSTTY_SRC" in /*) src=$GHOSTTY_SRC ;; *) src="$caller/$GHOSTTY_SRC" ;; esac
else
    # tmp/ is shared by every worktree (it is a symlink there), so one clone
    # and one zig cache serve them all; a second build at once is refused.
    src=tmp/ghostty
    mkdir -p tmp
    if ! mkdir tmp/ghostty.building 2>/dev/null; then
        echo "error: another build is using $src (remove tmp/ghostty.building if none is)" >&2
        exit 1
    fi
    trap 'rmdir "$repo/tmp/ghostty.building" 2>/dev/null || true' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [ ! -d "$src/.git" ]; then
        git clone --quiet --filter=blob:none --no-checkout "$url" "$src"
    fi
    # An older clone may point at the retired fork.
    git -C "$src" remote set-url origin "$url"
    git -C "$src" cat-file -e "$lock^{commit}" 2>/dev/null || git -C "$src" fetch --quiet origin "$lock"
    # Whatever the last build left (patched files, copied Swift, a failed
    # patch) goes; ignored build output and caches stay.
    git -C "$src" checkout --quiet --force --detach "$lock"
    git -C "$src" clean -fdq
    for patch in app/ghostty/patches/*.patch; do
        if ! git -C "$src" apply --index "$repo/$patch"; then
            echo "error: $patch does not apply to $lock; see dev/ghostty-app-plan.md (Building Ghostty from source)" >&2
            exit 1
        fi
    done
fi

# --delete: a Swift file removed here must not linger in the build.
rsync -a --delete app/macos/PCode/ "$src/macos/Sources/Features/PCode/"
# The fuzzy-match cases pcode's own tests pin, so both ports test one file.
rsync -a --delete app/macos/Tests/ tests/data/pick_fuzzy_cases.json tests/data/task_cases.json "$src/macos/Tests/Features/PCode/"
rsync -a --delete --exclude .build --exclude .swiftpm --exclude Package.resolved \
    app/macos/Deps/ "$src/macos/PCodeDeps/"
# Xcode reads pins only from the workspace's file, and drops every pin when its
# originHash doesn't match the package graph, so pcode keeps the whole file
# (upstream's Sparkle included) rather than merging pins into upstream's.
pins="$src/macos/Ghostty.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
cp app/macos/Deps/Package.resolved "$pins"

# cd -P: Xcode keys DerivedData by the project's path, so building through each
# worktree's tmp symlink left a ~6 GB copy per worktree. The real path gives
# them one shared copy (builds of it are already serialized by the lock above).
# shellcheck disable=SC2086
(cd -P "$src" && zig build -Doptimize=ReleaseFast \
    ${GHOSTTY_VERSION:+-Dversion-string="$GHOSTTY_VERSION"} ${ZIG_FLAGS:-})

built="$src/macos/build/ReleaseLocal/Ghostty.app"
echo "built $built"
if ! cmp -s app/macos/Deps/Package.resolved "$pins"; then
    echo "note: Xcode re-resolved the Swift packages (a new library or upstream bump?);" \
        "to pin what it chose: cp '$pins' app/macos/Deps/Package.resolved" >&2
fi

if [ -n "$out" ]; then
    rm -rf "$out"
    mkdir -p "$(dirname "$out")"
    cp -R "$built" "$out"
    app/scripts/brand.sh "$out" "${APP_VERSION:-}"
    echo "wrote $out"
    exit 0
fi
[ "$install" = 1 ] || exit 0

# Install into a new versioned bundle: overwriting a running one makes macOS
# kill it when its code signature pages stop matching.
name="${APP_NAME:-pcode}"
bundle_id="${BUNDLE_ID:-com.pcode.terminal}"
rev="$(git rev-parse --short HEAD)-g$(git -C "$src" rev-parse --short HEAD)"
if [ -n "$(git status --porcelain -- app)" ] || [ -n "${GHOSTTY_SRC:-}" ]; then
    rev="$rev-dirty-$(date +%H%M%S)"
fi
dest="builds/${name}-${rev}.app"
tmp="${dest}.tmp"

trash() {
    if [ -e "$1" ]; then
        mv "$1" "$HOME/.Trash/$(basename "$1").$(date +%s)"
    fi
}

mkdir -p builds
trash "$tmp"
cp -R "$built" "$tmp"
APP_NAME="$name" BUNDLE_ID="$bundle_id" app/scripts/brand.sh "$tmp"
trash "$dest"
mv "$tmp" "$dest"
ln -sfn "$(basename "$dest")" builds/current

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$dest" || true

echo "installed $dest (builds/current -> $(basename "$dest"))"
# Each install adds a ~300 MB bundle; drop the ones nothing is running.
app/scripts/prune.sh >/dev/null || true

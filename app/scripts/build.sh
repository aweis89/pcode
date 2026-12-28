#!/bin/sh
# Build Pcode.app from app/macos/Pcode.xcodeproj, then install it as
# builds/current (or write --out, compile-check, or test).
#
# The project is pcode's own: app/macos/App (app delegate, menu), the Swift
# vendored from upstream Ghostty in app/macos/Ghostty (the terminal surface
# layer; see its README), pcode's app code in app/macos/Sources and its tests in
# app/macos/Tests. It links GhosttyKit (libghostty), which
# app/scripts/ghosttykit.sh builds with zig and caches by app/ghostty.lock and
# the patches, so most builds never run zig.
#
# Usage:
#   app/scripts/build.sh [--release | --debug] [--clean]
#       Build (Release by default) and install as builds/current (main
#       checkout only).
#   app/scripts/build.sh --dev [--release | --debug] [--clean]
#       Build (Release by default) and install a second app beside the real
#       one, as ~/Applications/Pcode Dev.app (com.pcode.terminal.dev; any
#       checkout, worktrees included). builds/current is left alone, and the
#       app's own bundle ID keeps its defaults and sockets apart.
#   app/scripts/build.sh --no-install [--debug | --release] [--clean]
#       Build only / compile check (incremental Debug by default).
#   app/scripts/build.sh --out X.app [--debug | --release] [--clean]
#       Build, then copy and brand it as X.app (incremental Debug by default
#       locally; Release when --release is passed or CI is set).
#   app/scripts/build.sh --test [--clean] [-- <xcodebuild test args...>]
#       Run `xcodebuild test` (the PcodeTests unit tests, hosted by the app).
#       It runs in the slot, so paths in the args must be absolute.
#
# Builds from every checkout share a few build slots
# (~/Library/Caches/pcode/build-slots/<n>), each a copy of the sources (src)
# with its own DerivedData (derived). A build waits its turn for a slot, copies
# in the files that differ, and compiles there. So only that many builds ever
# compete for the machine, and a new worktree starts from a warm build instead
# of compiling everything. Edits made while a build runs don't reach it.
#
# Except with --clean, one of GitHub's Macs compiles or tests instead when one is
# free, and this one only signs and installs the result (remote_mac.py).
#
# Env:
#   PCODE_BUILD_ON           "local" to compile here, "github" to never do so
#   APP_NAME, BUNDLE_ID      the bundle's name and ID (brand.sh): a test build
#                            needs its own ID to stay apart from the real app
#                            (--dev defaults them to "Pcode Dev" and
#                            com.pcode.terminal.dev)
#   APP_VERSION              the bundle's version, with --out
#   CODESIGN_IDENTITY        signing identity forwarded to brand.sh (default:
#                            this machine's own certificate when installing, see
#                            local-identity.sh; "-", ad-hoc, otherwise)
#   PCODE_HARDENED_RUNTIME   "1" to enable Hardened Runtime + entitlements in
#                            brand.sh (automatic when CODESIGN_IDENTITY != "-")
#   PCODE_ENTITLEMENTS       optional entitlements plist forwarded to brand.sh
#   GHOSTTY_SRC, GHOSTTY_URL, GHOSTTY_VERSION, ZIG_FLAGS
#                            how GhosttyKit is built (see ghosttykit.sh)
#   PCODE_CLEAN_BUILD        "1" to delete the slot's DerivedData first (same
#                            as --clean)
#   PCODE_BUILD_SLOTS        how many builds may run at once on this machine
#                            (default 2)
#   PCODE_BUILD_JOBS         max concurrent jobs for xcodebuild/zig (default:
#                            min(4, max(2, ncpu/2)) locally, unthrottled in CI;
#                            "0" disables the cap)
#   PCODE_BUILD_PRIORITY     scheduling priority: nice (default locally),
#                            utility (keeps the machine cooler, but took twice
#                            as long on an M-series Mac), background
#                            (taskpolicy -b), or normal (default in CI)
#   PCODE_XCODE_VERBOSE      "1" to omit -quiet on xcodebuild build
#   PCODE_TESTS_VISIBLE      "1" to show test windows on the main screen
#                            instead of the virtual display
#
# Launch: open builds/current (or make app-restart)
set -eu

caller=$(pwd)
cd "$(dirname "$0")/../.."
repo=$(pwd)
# taskpolicy and sysctl live here, and agent shells can lack it.
PATH="$PATH:/usr/sbin"

usage() {
    cat >&2 <<'EOF'
usage:
  build.sh [--release | --debug] [--clean]
  build.sh --dev [--release | --debug] [--clean]
  build.sh --no-install [--debug | --release] [--clean]
  build.sh --out <path>.app [--debug | --release] [--clean]
  build.sh --test [--clean] [-- <xcodebuild test args...>]
EOF
    exit 2
}

mode=""
dev=0
out=""
config=""
clean="${PCODE_CLEAN_BUILD:-0}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dev) dev=1; shift ;;
        --no-install) [ -z "$mode" ] || usage; mode="no-install"; shift ;;
        --out)
            [ -z "$mode" ] || usage
            [ "$#" -ge 2 ] || usage
            mode="out"
            case "$2" in *.app) ;; *) usage ;; esac
            case "$2" in /*) out=$2 ;; *) out="$caller/$2" ;; esac
            shift 2
            ;;
        --test) [ -z "$mode" ] || usage; mode="test"; shift ;;
        --release) [ -z "$config" ] || usage; config="release"; shift ;;
        --debug) [ -z "$config" ] || usage; config="debug"; shift ;;
        --clean) clean=1; shift ;;
        --) shift; break ;;
        *) usage ;;
    esac
done

[ -n "$mode" ] || mode="install"
if [ "$dev" = 1 ] && [ "$mode" != "install" ]; then
    usage
fi
if [ "$#" -gt 0 ] && [ "$mode" != "test" ]; then
    usage
fi

is_ci=0
if [ -n "${CI:-}" ] || [ -n "${GITHUB_ACTIONS:-}" ]; then
    is_ci=1
fi

if [ -z "$config" ]; then
    case "$mode" in
        install) config="release" ;;
        test | no-install) config="debug" ;;
        out) if [ "$is_ci" = 1 ]; then config="release"; else config="debug"; fi ;;
    esac
fi
if [ "$mode" = "test" ] && [ "$config" = "release" ]; then
    echo "error: --test always uses the Debug configuration" >&2
    exit 2
fi
case "$config" in
    debug) configuration=Debug ;;
    release) configuration=Release ;;
esac

# Installing from a worktree would ship that branch's Swift as builds/current,
# which the next install from the main checkout silently replaces.
# --dev installs elsewhere, so it is fine from any checkout.
if [ "$mode" = "install" ] && [ "$dev" = 0 ] && [ "$(git rev-parse --git-dir)" != "$(git rev-parse --git-common-dir)" ]; then
    echo "error: install from the main checkout; in a worktree use --no-install or --out" >&2
    exit 1
fi

# Concurrency and scheduling policy (throttled locally, full speed in CI).
if [ "${PCODE_BUILD_JOBS+x}" = "x" ]; then
    build_jobs="$PCODE_BUILD_JOBS"
elif [ "$is_ci" = 1 ]; then
    build_jobs=""
else
    ncpu=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)
    build_jobs=$((ncpu / 2))
    [ "$build_jobs" -lt 2 ] && build_jobs=2
    [ "$build_jobs" -gt 4 ] && build_jobs=4
fi
if [ -n "$build_jobs" ]; then
    case "$build_jobs" in
        *[!0-9]*) echo "error: PCODE_BUILD_JOBS must be a non-negative integer" >&2; exit 2 ;;
    esac
    [ "$build_jobs" -eq 0 ] && build_jobs=""
fi
export PCODE_BUILD_JOBS="${build_jobs:-0}"

if [ "${PCODE_BUILD_PRIORITY+x}" = "x" ]; then
    build_priority="$PCODE_BUILD_PRIORITY"
elif [ "$is_ci" = 1 ]; then
    build_priority="normal"
else
    build_priority="nice"
fi
case "$build_priority" in
    utility | background | nice | normal | none | off | "") ;;
    *)
        echo "error: unknown PCODE_BUILD_PRIORITY=$build_priority (expected utility, background, nice, or normal)" >&2
        exit 2
        ;;
esac

# Fail fast with Command Line Tools selected instead of Xcode.
case "$(xcode-select -p 2>/dev/null)" in
    *.app/Contents/Developer) ;;
    *)
        echo "error: full Xcode is not selected (xcode-select -p: $(xcode-select -p 2>/dev/null || echo none))" >&2
        echo "       install Xcode, then: sudo xcode-select -s /Applications/Xcode.app && xcodebuild -downloadComponent MetalToolchain" >&2
        exit 2
        ;;
esac

run_throttled() {
    case "$build_priority" in
        utility) nice -n 10 taskpolicy -c utility "$@" ;;
        background) taskpolicy -b "$@" ;;
        nice) nice -n 10 "$@" ;;
        *) "$@" ;;
    esac
}

# Before build slots, each checkout had a DerivedData folder of 2-10 GB here.
# Drop those whose checkout is gone or that went unused for two weeks. Only
# folders build.sh made (they carry pcode-checkout) are touched: Xcode's own
# Pcode-<hash> folder from opening the project is left alone.
for dir in "$HOME/Library/Developer/Xcode/DerivedData"/Pcode-*; do
    [ -f "$dir/pcode-checkout" ] || continue
    checkout=$(cat "$dir/pcode-checkout" 2>/dev/null || true)
    if [ ! -d "$checkout" ] || [ -z "$(find "$dir" -maxdepth 1 -name pcode-checkout -mtime -14 2>/dev/null)" ]; then
        echo "Removing old DerivedData of ${checkout:-unknown checkout}"
        rm -rf "$dir"
    fi
done

# With ONLY=, compile just the test files it needs (and fail now if it names none).
test_sources=""
choose_test_sources() {
    [ "$mode" = "test" ] || return 0
    test_sources=$(/usr/bin/python3 app/scripts/test_sources.py "$@")
}
choose_test_sources "$@"

cache_root="$HOME/Library/Caches/pcode"
slots_root="$cache_root/build-slots"
slot_count="${PCODE_BUILD_SLOTS:-2}"
case "$slot_count" in
    *[!0-9]* | 0*) echo "error: PCODE_BUILD_SLOTS must be a positive integer" >&2; exit 2 ;;
esac
install_owner=""
slot_owner=""
fetched=$(mktemp -d)
trap 'rm -f "$slot_owner" "$install_owner"; rm -rf "$fetched"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# wait_turn <root> <count> <what>: sets $slot once this build owns one of them.
# Xcode's python3: the one on PATH may be a version manager's shim that fails here.
wait_turn() {
    waiting=""
    while :; do
        rc=0
        slot=$(/usr/bin/python3 app/scripts/build_slot.py "$1" "$2" $$ "$repo") || rc=$?
        [ "$rc" = 0 ] && break
        [ "$rc" = 75 ] || exit "$rc"
        if [ "$slot" != "$waiting" ]; then
            echo "waiting for $3 ($slot)..." >&2
            waiting=$slot
        fi
        sleep 2
    done
}
# Installs replace the same bundles, so they go one at a time and in order.
if [ "$mode" = "install" ]; then
    wait_turn "$cache_root/install-turn" 1 "another install"
    install_owner="$cache_root/install-turn/$slot/owner"
fi

# What this build is made of, before the checkout can move on.
note_revision() {
    rev="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)-g$(cut -c1-9 app/ghostty.lock)"
    dirty=$(git status --porcelain -- app 2>/dev/null || true)
}

# on_github: 0 once a Mac of GitHub's did it, 75 when it is for this one to do.
on_github() {
    # What only this machine has: another Ghostty, its screen, a build to start over.
    if [ -n "${GHOSTTY_SRC:-}${GHOSTTY_URL:-}${GHOSTTY_VERSION:-}${ZIG_FLAGS:-}${PCODE_TESTS_VISIBLE:-}" ] ||
        [ "$clean" = 1 ] || [ "${PCODE_UPDATE_PACKAGES:-0}" = 1 ]; then
        return 75
    fi
    case "$mode" in
        test) ;;
        no-install) /usr/bin/python3 app/scripts/remote_mac.py build "$config"; return ;;
        *) /usr/bin/python3 app/scripts/remote_mac.py build "$config" "$fetched/Pcode.app"; return ;;
    esac
    for argument in "$@"; do
        case "$argument" in
            -only-testing:PcodeTests/*) set -- "$@" "${argument#-only-testing:PcodeTests/}" ;;
            *) return 75 ;;
        esac
        shift
    done
    /usr/bin/python3 app/scripts/remote_mac.py test "$@"
}

note_revision
rc=0
on_github "$@" || rc=$?
case "$rc" in
    0) built="$fetched/Pcode.app" ;;
    75) . app/scripts/compile_here.sh ;;
    *) exit "$rc" ;;
esac

if [ "$mode" = "out" ]; then
    rm -rf "$out"
    mkdir -p "$(dirname "$out")"
    cp -R "$built" "$out"
    app/scripts/brand.sh "$out" "${APP_VERSION:-}"
    echo "wrote $out"
    exit 0
fi
[ "$mode" = "install" ] || exit 0

# Sign installed apps with the same certificate every time, so macOS keeps the
# privacy permissions the user granted across rebuilds. Not with Hardened Runtime:
# without a Team ID, library validation would refuse the bundled frameworks.
if [ -z "${CODESIGN_IDENTITY:-}" ] && [ "$is_ci" = 0 ] && [ "${PCODE_HARDENED_RUNTIME:-0}" != 1 ]; then
    CODESIGN_KEYCHAIN="$HOME/Library/Keychains/pcode-signing.keychain-db"
    rc=0
    CODESIGN_IDENTITY=$(app/scripts/local-identity.sh "$CODESIGN_KEYCHAIN") || rc=$?
    if [ "$rc" = 3 ]; then
        echo "note: this macOS can't sign with Pcode's own keychain; signing ad-hoc, so privacy permissions won't last across rebuilds" >&2
        CODESIGN_IDENTITY=-
        CODESIGN_KEYCHAIN=""
    elif [ "$rc" != 0 ]; then
        echo "error: no local signing certificate (CODESIGN_IDENTITY=- signs ad-hoc instead)" >&2
        exit 1
    fi
    export CODESIGN_KEYCHAIN CODESIGN_IDENTITY PCODE_HARDENED_RUNTIME=0
fi

lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

if [ "$dev" = 1 ]; then
    # One fixed bundle, replaced each time. A running copy is moved aside
    # (to the Trash) rather than overwritten, which would get it killed when
    # its code signature pages stop matching; an idle one is just deleted.
    name="${APP_NAME:-Pcode Dev}"
    dest="$HOME/Applications/${name}.app"
    tmp="${dest}.tmp"
    mkdir -p "$HOME/Applications"
    rm -rf "$tmp"
    cp -R "$built" "$tmp"
    APP_NAME="$name" BUNDLE_ID="${BUNDLE_ID:-com.pcode.terminal.dev}" app/scripts/brand.sh "$tmp"
    if [ -e "$dest" ]; then
        if pgrep -a -f "$dest/Contents/MacOS/" >/dev/null 2>&1; then
            mv "$dest" "$HOME/.Trash/${name}.app.$(date +%s)"
        else
            rm -rf "$dest"
        fi
    fi
    mv "$tmp" "$dest"
    "$lsregister" -f "$dest" || true
    echo "installed $dest (builds/current untouched)"
    exit 0
fi

# Install into a new versioned bundle: overwriting a running one makes macOS
# kill it when its code signature pages stop matching.
name="${APP_NAME:-pcode}"
bundle_id="${BUNDLE_ID:-com.pcode.terminal}"
if [ "$config" = "debug" ]; then
    rev="$rev-debug"
fi
if [ -n "$dirty" ] || [ -n "${GHOSTTY_SRC:-}" ]; then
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
# Installed builds share a bundle ID, and LaunchServices opens the one with the
# highest CFBundleVersion (among equals, not the newest), so make it rise.
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(date +%s)" "$tmp/Contents/Info.plist"
APP_NAME="$name" BUNDLE_ID="$bundle_id" app/scripts/brand.sh "$tmp"
trash "$dest"
mv "$tmp" "$dest"
ln -sfn "$(basename "$dest")" builds/current

"$lsregister" -f "$dest" || true

echo "installed $dest (builds/current -> $(basename "$dest"))"
# Each install adds a ~200 MB bundle; drop the ones nothing is running, in
# batches because each round of removals costs minutes of CPU (see prune.sh).
app/scripts/prune.sh --over 10 >/dev/null || true

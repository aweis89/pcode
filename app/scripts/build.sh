#!/bin/sh
# Build Pcode.app: upstream Ghostty at the commit in app/ghostty.lock, with
# pcode's patches (app/ghostty/patches) applied and pcode's Swift synced in,
# then install it as builds/current (or write --out, compile-check, or test).
#
# The patches are kept small: the `pcode;` APC handed to the app as an action,
# a few Zig fixes, and upstream Swift call sites into PCodeHooks. Everything
# else is pcode's own and synced into the checkout:
#   app/macos/PCode   -> macos/Sources/Features/PCode  (app code, PCodeHooks,
#                                                      the debug socket)
#   app/macos/Tests   -> macos/Tests/Features/PCode
#   app/macos/Deps    -> macos/PCodeDeps  (Swift package with every library)
#   app/macos/Deps/Package.resolved -> the Xcode workspace's package pins
#
# Usage:
#   app/scripts/build.sh [--release | --debug] [--clean] [--no-wait]
#       Build (ReleaseLocal by default) and install as builds/current (main
#       checkout only).
#   app/scripts/build.sh --dev [--release | --debug] [--clean] [--no-wait]
#       Build (ReleaseLocal by default) and install a second app beside the
#       real one, as ~/Applications/Pcode Dev.app (com.pcode.terminal.dev; any
#       checkout, worktrees included). builds/current is left alone, and the
#       app's own bundle ID keeps its defaults and sockets apart.
#   app/scripts/build.sh --no-install [--debug | --release] [--clean] [--no-wait]
#       Build only / compile check (incremental Debug by default).
#   app/scripts/build.sh --out X.app [--debug | --release] [--clean] [--no-wait]
#       Build, then copy and brand it as X.app (incremental Debug by default
#       locally; ReleaseLocal when --release is passed or CI is set).
#   app/scripts/build.sh --test [--clean] [--no-wait] [-- <xcodebuild test args...>]
#       Sync app/macos under the lock and run `xcodebuild test -scheme Ghostty`.
#
# --out is for test builds and CI: tmp/ghostty is shared, so copy a build out
# with this rather than afterwards, when another session's may have replaced it.
#
# Env:
#   APP_NAME, BUNDLE_ID      the bundle's name and ID (brand.sh): a test build
#                            needs its own ID to stay apart from the real app
#                            (--dev defaults them to "Pcode Dev" and
#                            com.pcode.terminal.dev)
#   APP_VERSION              the bundle's version, with --out
#   CODESIGN_IDENTITY        signing identity forwarded to brand.sh (default "-")
#   PCODE_HARDENED_RUNTIME   "1" to enable Hardened Runtime + entitlements in
#                            brand.sh (automatic when CODESIGN_IDENTITY != "-")
#   PCODE_ENTITLEMENTS       optional entitlements plist forwarded to brand.sh
#   GHOSTTY_SRC              build in this Ghostty checkout as it is, patches
#                            already applied (no fetch, reset or patching;
#                            pcode's Swift is still synced in): for working on
#                            the patches themselves
#   GHOSTTY_URL              where to fetch the locked commit (default: upstream)
#   GHOSTTY_VERSION          passed to zig as -Dversion-string
#   ZIG_FLAGS                extra zig build flags (defaults to native arch via
#                            -Dxcframework-target=native unless overridden)
#   PCODE_CLEAN_BUILD        "1" to force a full upstream reset + zig rebuild
#                            (same as --clean)
#   PCODE_NO_WAIT            "1" to fail instead of waiting on tmp/ghostty.building
#                            (same as --no-wait)
#   PCODE_LOCK_WAIT_TIMEOUT  optional max seconds to wait for tmp/ghostty.building
#   PCODE_LOCK_NOPID_GRACE   seconds before reclaiming a pid-less/corrupt lock
#                            directory with no active build in tmp/ghostty
#                            (default: 30)
#   PCODE_BUILD_JOBS         max concurrent jobs for xcodebuild/zig (default:
#                            min(4, max(2, ncpu/2)) locally, unthrottled in CI;
#                            "0" disables the cap)
#   PCODE_BUILD_PRIORITY     scheduling priority: utility (default locally),
#                            background (taskpolicy -b), nice, or normal
#                            (default in CI)
#   PCODE_XCODE_VERBOSE      "1" to omit -quiet on xcodebuild build
#
# Launch: open builds/current (or make app-restart)
set -eu

caller=$(pwd)
cd "$(dirname "$0")/../.."
repo=$(pwd)

usage() {
    cat >&2 <<'EOF'
usage:
  build.sh [--release | --debug] [--clean] [--no-wait]
  build.sh --dev [--release | --debug] [--clean] [--no-wait]
  build.sh --no-install [--debug | --release] [--clean] [--no-wait]
  build.sh --out <path>.app [--debug | --release] [--clean] [--no-wait]
  build.sh --test [--clean] [--no-wait] [-- <xcodebuild test args...>]
EOF
    exit 2
}

mode=""
dev=0
out=""
config=""
clean="${PCODE_CLEAN_BUILD:-0}"
no_wait="${PCODE_NO_WAIT:-0}"
no_pid_grace="${PCODE_LOCK_NOPID_GRACE:-30}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --dev)
            dev=1
            shift
            ;;
        --no-install)
            [ -z "$mode" ] || usage
            mode="no-install"
            shift
            ;;
        --out)
            [ -z "$mode" ] || usage
            [ "$#" -ge 2 ] || usage
            mode="out"
            out="$2"
            # It is replaced whole (rm -rf), so only ever a bundle path.
            case "$out" in *.app) ;; *) echo "error: --out takes a <path>.app" >&2; exit 2 ;; esac
            case "$out" in /*) ;; *) out="$caller/$out" ;; esac
            shift 2
            ;;
        --test)
            [ -z "$mode" ] || usage
            mode="test"
            shift
            ;;
        --debug)
            config="debug"
            shift
            ;;
        --release)
            config="release"
            shift
            ;;
        --clean)
            clean=1
            shift
            ;;
        --no-wait)
            no_wait=1
            shift
            ;;
        --wait)
            no_wait=0
            shift
            ;;
        --)
            shift
            break
            ;;
        *)
            usage
            ;;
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
        test) config="debug" ;;
        no-install) config="debug" ;;
        out)
            if [ "$is_ci" = 1 ]; then
                config="release"
            else
                config="debug"
            fi
            ;;
    esac
fi

if [ "$mode" = "test" ] && [ "$config" = "release" ]; then
    echo "error: --test always uses Debug configuration (Ghostty scheme test action)" >&2
    exit 2
fi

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

case "$no_pid_grace" in
    ''|*[!0-9]*) echo "error: PCODE_LOCK_NOPID_GRACE must be a non-negative integer" >&2; exit 2 ;;
esac
if [ -n "${PCODE_LOCK_WAIT_TIMEOUT:-}" ]; then
    case "$PCODE_LOCK_WAIT_TIMEOUT" in
        *[!0-9]*) echo "error: PCODE_LOCK_WAIT_TIMEOUT must be a non-negative integer" >&2; exit 2 ;;
    esac
fi

if [ "${PCODE_BUILD_PRIORITY+x}" = "x" ]; then
    build_priority="$PCODE_BUILD_PRIORITY"
elif [ "$is_ci" = 1 ]; then
    build_priority="normal"
else
    build_priority="utility"
fi
case "$build_priority" in
    utility|background|nice|normal|none|off|"") ;;
    *)
        echo "error: unknown PCODE_BUILD_PRIORITY=$build_priority (expected utility, background, nice, or normal)" >&2
        exit 2
        ;;
esac

# Fail fast on missing toolchains: without these the build dies much later with
# "taskpolicy: posix_spawn: No such file or directory" (no zig) or a zig build
# runner segfault (Command Line Tools selected instead of Xcode).
if ! command -v zig >/dev/null 2>&1; then
    echo "error: zig not found; install it (brew install zig) or put it on PATH" >&2
    exit 2
fi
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
        utility)
            nice -n 10 taskpolicy -c utility "$@"
            ;;
        background)
            taskpolicy -b "$@"
            ;;
        nice)
            nice -n 10 "$@"
            ;;
        normal|none|off|"")
            "$@"
            ;;
        *)
            echo "error: unknown PCODE_BUILD_PRIORITY=$build_priority (expected utility, background, nice, or normal)" >&2
            exit 2
            ;;
    esac
}

# Xcode makes a DerivedData folder (6-11 GB) per project path and never removes
# one, so old checkouts, GHOSTTY_SRC builds and deleted worktrees piled up until
# the disk filled mid-build. Drop every Ghostty-* folder built from a different
# project path, unless it was used in the last day (a build may be using it).
prune_derived_data() {
    keep=$1
    root="$HOME/Library/Developer/Xcode/DerivedData"
    [ -d "$root" ] || return 0
    for dir in "$root"/Ghostty-*; do
        [ -d "$dir" ] || continue
        workspace=$(plutil -extract WorkspacePath raw -o - "$dir/info.plist" 2>/dev/null || true)
        [ "$workspace" = "$keep" ] && continue
        if [ -z "$(find "$dir" -maxdepth 1 -name info.plist -mtime -1 2>/dev/null)" ]; then
            echo "Removing stale DerivedData $(basename "$dir") (${workspace:-unknown project})"
            rm -rf "$dir"
        fi
    done
}

run_xcodebuild() {
    # External compiler/SDK env vars can confuse xcodebuild.
    # DISABLE_SWIFTLINT: CodeEditTextView and CodeEditSourceEditor apply the
    # SwiftLintPlugin build-tool plugin to themselves. Its prebuild command
    # declares an Output directory it never creates, so Xcode reports
    # "Running SwiftLint for ..." as a failed command on every build even
    # though the lint passes. Linting vendored packages is their business, and
    # the plugin skips itself when this is set. Pcode's own Swift is unaffected.
    run_throttled env \
        -u CC -u CXX -u CFLAGS -u CXXFLAGS -u LDFLAGS \
        -u SDKROOT -u MACOSX_DEPLOYMENT_TARGET -u CONFIGURATION -u ARCHS \
        DISABLE_SWIFTLINT=1 \
        xcodebuild "$@"
}

# Build settings for every Debug xcodebuild (build and test alike: a setting on
# one but not the other changes the build description, so switching between
# `make app-build` and `make app-test` would rebuild everything).
# - COMPILATION_CACHE_ENABLE_CACHING: Xcode's compilation cache. Each Swift and
#   C compile job is keyed by its exact inputs and replayed from the shared CAS
#   (DerivedData/CompilationCache.noindex, size-limited by Xcode) when they
#   match. Worktrees take turns in the one tmp/ghostty checkout, so going back
#   to a tree built recently (A, B, A) replays A's objects instead of
#   recompiling everything B's interface changes invalidated. That matters
#   more than it sounds: going back to a tree whose file set differs (B added
#   Swift files) recompiled all ~350 of pcode's files. Measured at -jobs 4: A
#   after B went from ~90 s to ~18 s once both trees had been built, and a
#   reverted edit replays instead of recompiling. Explicit modules, which
#   caching requires, are already on by Xcode's default. CI starts with an
#   empty cache every run, so it would only pay for the writes there.
# - COMPILER_INDEX_STORE_ENABLE=NO: nothing reads this checkout's index (no one
#   opens it in Xcode), and writing it slows every compile.
debug_xcode_settings="COMPILER_INDEX_STORE_ENABLE=NO"
[ "$is_ci" = 1 ] || debug_xcode_settings="$debug_xcode_settings COMPILATION_CACHE_ENABLE_CACHING=YES"

# Determine effective xcframework target (native arch by default for speed;
# pass ZIG_FLAGS=-Dxcframework-target=universal if a fat binary is needed).
has_xcframework_target=0
xcframework_target="native"
case " ${ZIG_FLAGS:-} " in
    *" -Dxcframework-target=universal "*)
        has_xcframework_target=1
        xcframework_target="universal"
        ;;
    *" -Dxcframework-target=native "*)
        has_xcframework_target=1
        xcframework_target="native"
        ;;
    *" -Dxcframework-target="*)
        has_xcframework_target=1
        xcframework_target="custom"
        ;;
esac

lock=$(tr -d '[:space:]' < app/ghostty.lock)
url="${GHOSTTY_URL:-https://github.com/ghostty-org/ghostty.git}"

compute_upstream_stamp() {
    {
        printf 'lock=%s\n' "$lock"
        for patch in app/ghostty/patches/*.patch; do
            [ -f "$patch" ] || continue
            printf 'patch=%s\n' "$patch"
            shasum -a 256 "$patch"
        done
    } | shasum -a 256 | awk '{print $1}'
}

want_upstream_stamp=$(compute_upstream_stamp)

compute_zig_stamp() {
    {
        printf 'upstream=%s\n' "$want_upstream_stamp"
        printf 'version=%s\n' "${GHOSTTY_VERSION:-}"
        printf 'xcframework_target=%s\n' "$xcframework_target"
        printf 'zig_flags=%s\n' "${ZIG_FLAGS:-}"
        printf 'arch=%s\n' "$(uname -m)"
    } | shasum -a 256 | awk '{print $1}'
}

want_zig_stamp=$(compute_zig_stamp)

upstream_is_clean() {
    [ "$clean" = 0 ] || return 1
    [ -d "$real_src/.git" ] || return 1
    [ -f "$real_src/.pcode-upstream-stamp" ] || return 1
    saved_stamp=""
    saved_tree=""
    read -r saved_stamp saved_tree < "$real_src/.pcode-upstream-stamp" || return 1
    [ "$saved_stamp" = "$want_upstream_stamp" ] || return 1
    [ -n "$saved_tree" ] || return 1
    [ "$(git -C "$real_src" rev-parse HEAD 2>/dev/null || true)" = "$lock" ] || return 1
    [ "$(git -C "$real_src" write-tree 2>/dev/null || true)" = "$saved_tree" ] || return 1
    # Package.resolved is managed separately (overwritten with pcode's pins).
    git -C "$real_src" diff --quiet -- . ':!macos/Ghostty.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved' 2>/dev/null || return 1
    # Xcode uses synchronized root groups for Sources/Tests, so any stray
    # untracked file outside pcode's managed directories would be compiled in.
    untracked=$(git -C "$real_src" ls-files --others --exclude-standard -- . \
        ':!macos/Sources/Features/PCode' \
        ':!macos/Tests/Features/PCode' \
        ':!macos/PCodeDeps' \
        ':!.pcode-upstream-stamp' \
        ':!.pcode-zig-stamp' 2>/dev/null || echo err)
    [ -z "$untracked" ] || return 1
    return 0
}

zig_outputs_ready() {
    [ "$clean" = 0 ] || return 1
    [ "$upstream_reset" = 0 ] || return 1
    [ -f "$real_src/.pcode-zig-stamp" ] || return 1
    saved_zig=$(cat "$real_src/.pcode-zig-stamp" 2>/dev/null || true)
    [ "$saved_zig" = "$want_zig_stamp" ] || return 1
    [ -f "$real_src/macos/GhosttyKit.xcframework/Info.plist" ] || return 1
    # An interrupted zig build can leave Info.plist and Headers without the
    # library itself, which breaks every later xcodebuild until a rebuild.
    set -- "$real_src"/macos/GhosttyKit.xcframework/*/libghostty*.a
    [ -f "$1" ] || return 1
    [ -d "$real_src/zig-out/share/ghostty" ] || return 1
    [ -d "$real_src/zig-out/share/terminfo" ] || return 1
    if [ "$xcframework_target" = "universal" ]; then
        [ -d "$real_src/macos/GhosttyKit.xcframework/macos-arm64_x86_64" ] || return 1
    fi
    return 0
}

lock_dir=""
lock_held=0
lock_pid_written=0
reap_dir=""
reap_held=0
tmp_real=""
queue_dir=""
ticket=""

read_lock_pid() {
    if [ -f "$lock_dir/pid" ]; then
        { tr -d '[:space:]' < "$lock_dir/pid"; } 2>/dev/null || true
    fi
}

write_lock_pid() {
    if printf '%s\n' "$$" > "$lock_dir/.pid.$$" 2>/dev/null && mv -f "$lock_dir/.pid.$$" "$lock_dir/pid" 2>/dev/null; then
        lock_pid_written=1
    fi
}

release_lock() {
    if [ -n "$ticket" ]; then
        rm -f "$ticket"
        ticket=""
    fi
    if [ "$reap_held" = 1 ]; then
        rmdir "$reap_dir" 2>/dev/null || true
        reap_held=0
    fi
    if [ "$lock_held" = 1 ]; then
        cur_pid=$(read_lock_pid)
        if [ "$cur_pid" = "$$" ] || { [ "$lock_pid_written" = 0 ] && [ -z "$cur_pid" ]; }; then
            rm -f "$lock_dir/pid" "$lock_dir/.pid.$$" 2>/dev/null || true
            rmdir "$lock_dir" 2>/dev/null || true
        fi
        lock_held=0
        lock_pid_written=0
    fi
}

ghostty_build_active() {
    lsof_bin=$(command -v lsof 2>/dev/null || true)
    if [ -z "$lsof_bin" ] && [ -x /usr/sbin/lsof ]; then
        lsof_bin=/usr/sbin/lsof
    fi
    # Fail safe if lsof is unavailable: don't reap blindly.
    [ -n "$lsof_bin" ] || return 0
    "$lsof_bin" -a -d cwd -c xcodebuild -c zig -c git -c swift-frontend -F n 2>/dev/null \
        | awk -v p="n$tmp_real/ghostty" '$0 == p || index($0, p "/") == 1 { found=1; exit } END { exit !found }'
}

# Reclaim a stale lock and immediately take ownership under a short-lived
# reaper lock so concurrent waiters cannot TOCTOU-steal a freshly acquired lock.
# Returns 0 only if this process now holds $lock_dir (with pid written).
try_reap_and_acquire_stale_lock() {
    [ -d "$lock_dir" ] || return 1

    # Serialize reclamation across concurrent waiters.
    if ! mkdir "$reap_dir" 2>/dev/null; then
        reap_mtime=$(stat -f '%m' "$reap_dir" 2>/dev/null || echo "")
        if [ -n "$reap_mtime" ]; then
            reap_age=$(($(date +%s) - reap_mtime))
            if [ "$reap_age" -ge 30 ]; then
                rmdir "$reap_dir" 2>/dev/null || true
            fi
        fi
        mkdir "$reap_dir" 2>/dev/null || return 1
    fi
    reap_held=1

    reap_reason=""
    if [ -d "$lock_dir" ]; then
        owner_pid=$(read_lock_pid)
        valid_pid=0
        case "$owner_pid" in
            ''|*[!0-9]*) valid_pid=0 ;;
            *) valid_pid=1 ;;
        esac

        if [ "$valid_pid" = 1 ]; then
            if ! kill -0 "$owner_pid" 2>/dev/null; then
                sleep 1
                owner_pid2=$(read_lock_pid)
                if [ "$owner_pid2" = "$owner_pid" ] && ! kill -0 "$owner_pid" 2>/dev/null && ! ghostty_build_active; then
                    reap_reason="dead pid $owner_pid"
                fi
            fi
        else
            # Missing, empty, or corrupt pid file: wait out a grace window and
            # verify no build tool is actively working inside tmp/ghostty.
            lock_mtime=$(stat -f '%m' "$lock_dir" 2>/dev/null || echo "")
            if [ -n "$lock_mtime" ]; then
                age=$(($(date +%s) - lock_mtime))
                if [ "$age" -ge "$no_pid_grace" ] && ! ghostty_build_active; then
                    owner_pid2=$(read_lock_pid)
                    lock_mtime2=$(stat -f '%m' "$lock_dir" 2>/dev/null || echo "")
                    case "$owner_pid2" in
                        ''|*[!0-9]*)
                            if [ "$lock_mtime2" = "$lock_mtime" ]; then
                                reap_reason="no valid pid after ${age}s"
                            fi
                            ;;
                    esac
                fi
            fi
        fi
    fi

    acquired=0
    if [ -n "$reap_reason" ]; then
        stale="${lock_dir}.stale.$$"
        if mv "$lock_dir" "$stale" 2>/dev/null; then
            rm -rf "$stale"
            echo "note: reclaimed stale lock tmp/ghostty.building ($reap_reason)" >&2
            if mkdir "$lock_dir" 2>/dev/null; then
                lock_held=1
                write_lock_pid
                acquired=1
            fi
        fi
    fi

    rmdir "$reap_dir" 2>/dev/null || true
    reap_held=0
    [ "$acquired" = 1 ]
}

# Waiters take the lock in arrival order. Without this, every waiter retried
# mkdir every 2s and whoever happened to poll first won, so with several
# sessions building one could wait 10+ minutes while later arrivals went
# ahead. Each waiter leaves a ticket named <epoch>.<pid> in ghostty.queue and
# only the oldest live ticket may take the lock; dead waiters' tickets are
# dropped. A build.sh without the queue still takes the lock by mkdir alone.
# Ticket names are digits only, so the unquoted expansion below is safe; any
# other entry in the directory is ignored.
queue_tickets() {
    ls "$queue_dir" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+$' | sort -t. -k1,1n -k2,2n
}

queue_head() {
    for t in $(queue_tickets); do
        pid=${t##*.}
        # A stale ticket carrying our own pid (reused after a crash) would
        # otherwise look live forever and stall everyone behind it.
        if [ "$pid" = "$$" ] && [ "$queue_dir/$t" != "$ticket" ]; then
            rm -f "$queue_dir/$t"
            continue
        fi
        # A live pid alone isn't enough: after a crash or reboot an old
        # ticket's pid can belong to anything, and it would block the queue.
        # A stopped waiter (Ctrl-Z) keeps its place but doesn't block.
        case "$(ps -o state=,command= -p "$pid" 2>/dev/null)" in
            T*build.sh*) continue ;;
            *build.sh*)
                printf '%s\n' "$t"
                return 0
                ;;
        esac
        rm -f "$queue_dir/$t"
    done
}

acquire_lock() {
    mkdir -p tmp
    tmp_real=$(cd -P tmp && pwd)
    lock_dir="$tmp_real/ghostty.building"
    reap_dir="${lock_dir}.reaping"
    queue_dir="$tmp_real/ghostty.queue"
    waited=0
    announced=0

    trap 'release_lock' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    if [ "$no_wait" = 0 ]; then
        mkdir -p "$queue_dir"
        rm -f "$queue_dir"/*."$$"
        ticket="$queue_dir/$(date +%s).$$"
        : > "$ticket"
    fi

    while true; do
        my_turn=1
        if [ -n "$ticket" ] && [ -f "$ticket" ] && [ "$(queue_head)" != "${ticket##*/}" ]; then
            my_turn=0
        fi
        if [ "$my_turn" = 1 ]; then
            if mkdir "$lock_dir" 2>/dev/null; then
                lock_held=1
                write_lock_pid
                if [ -n "$ticket" ]; then rm -f "$ticket"; ticket=""; fi
                return 0
            fi
            if try_reap_and_acquire_stale_lock; then
                if [ -n "$ticket" ]; then rm -f "$ticket"; ticket=""; fi
                return 0
            fi
        fi
        if [ "$no_wait" = 1 ]; then
            echo "error: another build is using $src (remove tmp/ghostty.building if none is)" >&2
            exit 1
        fi
        if [ -n "${PCODE_LOCK_WAIT_TIMEOUT:-}" ] && [ "$waited" -ge "$PCODE_LOCK_WAIT_TIMEOUT" ]; then
            echo "error: timed out after ${waited}s waiting for $lock_dir" >&2
            exit 1
        fi
        if [ "$announced" = 0 ]; then
            holder_pid=$(read_lock_pid)
            ahead=0
            if [ -n "$ticket" ]; then
                for t in $(queue_tickets); do
                    [ "$t" = "${ticket##*/}" ] && break
                    ahead=$((ahead + 1))
                done
            fi
            if [ -n "$holder_pid" ]; then
                echo "waiting for tmp/ghostty.building (held by pid $holder_pid; $ahead queued ahead)..." >&2
            else
                echo "waiting for tmp/ghostty.building ($ahead queued ahead)..." >&2
            fi
            announced=1
        fi
        sleep 2
        waited=$((waited + 2))
    done
}

upstream_reset=0
if [ -n "${GHOSTTY_SRC:-}" ]; then
    case "$GHOSTTY_SRC" in /*) src=$GHOSTTY_SRC ;; *) src="$caller/$GHOSTTY_SRC" ;; esac
    real_src=$(cd -P "$src" && pwd)
else
    # tmp/ is shared by every worktree (it is a symlink there), so one clone
    # and one zig cache serve them all; concurrent builds serialize via the lock.
    src=tmp/ghostty
    acquire_lock

    if [ ! -d "$src/.git" ]; then
        git clone --quiet --filter=blob:none --no-checkout "$url" "$src"
    fi
    # cd -P: Xcode keys DerivedData by the project's path, so building through
    # each worktree's tmp symlink left a ~6 GB copy per worktree. The real path
    # gives them one shared copy (builds of it are serialized by the lock above).
    real_src=$(cd -P "$src" && pwd)
    prune_derived_data "$real_src/macos/Ghostty.xcodeproj"

    if ! upstream_is_clean; then
        upstream_reset=1
        rm -f "$real_src/.pcode-upstream-stamp" "$real_src/.pcode-zig-stamp"
        # An older clone may point at the retired fork.
        git -C "$real_src" remote set-url origin "$url"
        git -C "$real_src" cat-file -e "$lock^{commit}" 2>/dev/null || git -C "$real_src" fetch --quiet origin "$lock"
        # Whatever the last build left (patched files, copied Swift, a failed
        # patch) goes; ignored build output and caches stay.
        git -C "$real_src" checkout --quiet --force --detach "$lock"
        git -C "$real_src" clean -fdq
        for patch in app/ghostty/patches/*.patch; do
            [ -f "$patch" ] || continue
            if ! git -C "$real_src" apply --index "$repo/$patch"; then
                echo "error: $patch does not apply to $lock; see dev/ghostty-app-plan.md (Building Ghostty from source)" >&2
                exit 1
            fi
        done
        patched_tree=$(git -C "$real_src" write-tree)
        printf '%s %s\n' "$want_upstream_stamp" "$patched_tree" > "$real_src/.pcode-upstream-stamp"
    fi
fi

mkdir -p \
    "$real_src/macos/Sources/Features/PCode" \
    "$real_src/macos/Tests/Features/PCode" \
    "$real_src/macos/PCodeDeps"
# -rc --delete (without -t): untouched Swift files keep their existing mtimes
# so Xcode compiles incrementally, while files whose contents changed (even
# with an older mtime from another worktree) get the current mtime so Xcode
# always recompiles them.
rsync -rc --delete app/macos/PCode/ "$real_src/macos/Sources/Features/PCode/"
# The fuzzy-match cases pcode's own tests pin, so both ports test one file.
rsync -rc --delete app/macos/Tests/ tests/data/pick_fuzzy_cases.json tests/data/task_cases.json tests/data/schedule_cases.json tests/data/work_items.json "$real_src/macos/Tests/Features/PCode/"
rsync -rc --delete --exclude .build --exclude .swiftpm --exclude Package.resolved \
    app/macos/Deps/ "$real_src/macos/PCodeDeps/"
# Xcode reads pins only from the workspace's file, and drops every pin when its
# originHash doesn't match the package graph, so pcode keeps the whole file
# (upstream's Sparkle included) rather than merging pins into upstream's.
# Only overwrite when contents differ so untouched builds keep their mtime.
pins="$real_src/macos/Ghostty.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
if ! cmp -s app/macos/Deps/Package.resolved "$pins" 2>/dev/null; then
    mkdir -p "$(dirname "$pins")"
    cp app/macos/Deps/Package.resolved "$pins"
fi

# Build libghostty (GhosttyKit.xcframework) + resources only when needed:
# skipped when upstream lock/patches/zig flags are unchanged and outputs exist.
need_zig=1
if [ -z "${GHOSTTY_SRC:-}" ] && zig_outputs_ready; then
    need_zig=0
fi

if [ "$need_zig" = 1 ]; then
    rm -f "$real_src/.pcode-zig-stamp"
    extra_xcframework_flag=""
    [ "$has_xcframework_target" = 0 ] && extra_xcframework_flag="-Dxcframework-target=native"
    # Fetch every package up front. When a lazily fetched package fails to
    # download mid-build, Zig 0.17 reports nothing and segfaults at
    # 0xaaaaaaaaaaaaaaaa; a separate fetch surfaces the real error instead.
    (cd "$real_src" && zig build --fetch=all)
    # shellcheck disable=SC2086
    (cd "$real_src" && run_throttled zig build \
        -Doptimize=ReleaseFast \
        -Demit-macos-app=false \
        ${build_jobs:+-j"$build_jobs"} \
        ${GHOSTTY_VERSION:+-Dversion-string="$GHOSTTY_VERSION"} \
        $extra_xcframework_flag \
        ${ZIG_FLAGS:-})
    # Ghostty's Xcode project references ../zig-out/share/man, which zig's
    # macos_app step normally creates via GhosttyDocs.installDummy.
    mkdir -p "$real_src/zig-out/share/man"
    [ -f "$real_src/zig-out/share/man/.placeholder" ] || : > "$real_src/zig-out/share/man/.placeholder"
    if [ -z "${GHOSTTY_SRC:-}" ]; then
        printf '%s\n' "$want_zig_stamp" > "$real_src/.pcode-zig-stamp"
    fi
else
    mkdir -p "$real_src/zig-out/share/man"
    [ -f "$real_src/zig-out/share/man/.placeholder" ] || : > "$real_src/zig-out/share/man/.placeholder"
fi

if [ "$mode" = "test" ]; then
    if [ "$#" -eq 0 ]; then
        set -- -skip-testing:GhosttyUITests
    fi
    # xcodebuild passes only TEST_RUNNER_-prefixed variables (prefix stripped) to
    # the test host. PCODE_TESTS_VISIBLE=1 shows test windows on the main screen
    # instead of the virtual display (Tests/PCodeTestDisplay.swift).
    if [ -n "${PCODE_TESTS_VISIBLE:-}" ]; then
        export TEST_RUNNER_PCODE_TESTS_VISIBLE="$PCODE_TESTS_VISIBLE"
    fi
    # shellcheck disable=SC2086
    (cd "$real_src/macos" && run_xcodebuild test \
        -scheme Ghostty \
        -skipPackagePluginValidation \
        ${build_jobs:+-jobs "$build_jobs"} \
        $debug_xcode_settings \
        "$@")
    exit 0
fi

quiet_flag=""
[ "${PCODE_XCODE_VERBOSE:-0}" = 1 ] || quiet_flag="-quiet"

if [ "$config" = "debug" ]; then
    # Incremental Debug build via the shared Ghostty scheme so compile checks,
    # local --out test builds, and `make app-test` all share one DerivedData.
    # shellcheck disable=SC2086
    (cd "$real_src/macos" && run_xcodebuild build \
        -scheme Ghostty \
        -configuration Debug \
        -skipPackagePluginValidation \
        $debug_xcode_settings \
        $quiet_flag \
        ${build_jobs:+-jobs "$build_jobs"})
    built_products_dir=$(cd "$real_src/macos" && env \
        -u CC -u CXX -u CFLAGS -u CXXFLAGS -u LDFLAGS \
        -u SDKROOT -u MACOSX_DEPLOYMENT_TARGET -u CONFIGURATION -u ARCHS \
        xcodebuild -scheme Ghostty -configuration Debug -skipPackagePluginValidation -showBuildSettings 2>/dev/null \
        | awk -F' = ' '/^[[:space:]]*BUILT_PRODUCTS_DIR = / { print $2; exit }')
    if [ -z "$built_products_dir" ] || [ ! -d "$built_products_dir/Ghostty.app" ]; then
        echo "error: could not locate built Debug Ghostty.app (BUILT_PRODUCTS_DIR=${built_products_dir:-<empty>})" >&2
        exit 1
    fi
    built="$built_products_dir/Ghostty.app"
else
    arch_flag=""
    if [ "$xcframework_target" = "native" ]; then
        arch_flag="-arch $(uname -m)"
    fi
    # shellcheck disable=SC2086
    (cd "$real_src/macos" && run_xcodebuild \
        -target Ghostty \
        -configuration ReleaseLocal \
        -skipPackagePluginValidation \
        SYMROOT="$real_src/macos/build" \
        $arch_flag \
        $quiet_flag \
        ${build_jobs:+-jobs "$build_jobs"})
    built="$real_src/macos/build/ReleaseLocal/Ghostty.app"
fi

echo "built $built ($config)"
if ! cmp -s app/macos/Deps/Package.resolved "$pins"; then
    echo "note: Xcode re-resolved the Swift packages (a new library or upstream bump?);" \
        "to pin what it chose: cp '$pins' app/macos/Deps/Package.resolved" >&2
fi

if [ "$mode" = "out" ]; then
    rm -rf "$out"
    mkdir -p "$(dirname "$out")"
    cp -R "$built" "$out"
    app/scripts/brand.sh "$out" "${APP_VERSION:-}"
    echo "wrote $out"
    exit 0
fi
[ "$mode" = "install" ] || exit 0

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
rev="$(git rev-parse --short HEAD)-g$(git -C "$real_src" rev-parse --short HEAD)"
if [ "$config" = "debug" ]; then
    rev="$rev-debug"
fi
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

"$lsregister" -f "$dest" || true

echo "installed $dest (builds/current -> $(basename "$dest"))"
# Each install adds a ~300 MB bundle; drop the ones nothing is running.
app/scripts/prune.sh >/dev/null || true

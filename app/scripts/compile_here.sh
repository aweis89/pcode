# shellcheck shell=sh disable=SC2154
# Compile or test Pcode.app on this Mac, in a build slot. Sourced by build.sh, whose
# variables and arguments it uses; sets $built to the app, and exits after a test.

# Before taking a slot: a zig build is long, and queues on a lock of its own.
app/scripts/ghosttykit.sh
wait_turn "$slots_root" "$slot_count" "a build slot"
slot_dir="$slots_root/$slot"
slot_owner="$slot_dir/owner"
src="$slot_dir/src"
derived="$slot_dir/derived"
echo "building in slot $slot"

if [ "$clean" = 1 ]; then
    echo "Emptying $derived (--clean)"
    rm -rf "$derived"
fi
mkdir -p "$src/app" "$src/tests/data" "$derived"
# Every worktree's test results land here; keep a few days of them.
find "$derived/Logs" -name '*.xcresult' -prune -mtime +3 -exec rm -rf {} + 2>/dev/null || true

# Compare contents, not dates, and don't copy dates: a file keeps its date in the
# slot until its contents change, which is what tells Xcode to recompile it.
sync_sources() {
    rsync -rlpc --delete --exclude /macos/GhosttyKit --exclude xcuserdata \
        --exclude .build --exclude .swiftpm --exclude .DS_Store "$repo/app/" "$src/app/"
    rsync -rlpc --delete "$repo/tests/data/" "$src/tests/data/"
    kit=$(readlink "$repo/app/macos/GhosttyKit")
    if [ "$(readlink "$src/app/macos/GhosttyKit" 2>/dev/null || true)" != "$kit" ]; then
        rm -f "$src/app/macos/GhosttyKit"
        ln -s "$kit" "$src/app/macos/GhosttyKit"
    fi
}
# Again, now that the wait is over: a merge may have moved the lock meanwhile.
app/scripts/ghosttykit.sh
note_revision # again: the checkout may have moved on during the wait
sync_sources
choose_test_sources "$@" # again: the files just copied may not be those of before the wait

# in_slot <command...>: run it in the slot's sources. Errors name files there;
# point them at this checkout, or whoever reads them edits the slot's copy.
sed_escape() { printf '%s' "$1" | sed 's/[\\&|.*^$[]/\\&/g'; }
to_checkout="s|$(sed_escape "$src")/|$(sed_escape "$repo")/|g"
in_slot() {
    rm -f "$slot_dir/status"
    {
        rc=0
        (cd "$src" && "$@") 2>&1 || rc=$?
        echo "$rc" > "$slot_dir/status"
    } | LC_ALL=C sed -l "$to_checkout" # C: other locales stop at a byte that isn't UTF-8
    return "$(cat "$slot_dir/status" 2>/dev/null || echo 1)"
}

# External compiler/SDK env vars can confuse xcodebuild.
# DISABLE_SWIFTLINT: CodeEditTextView and CodeEditSourceEditor apply the
# SwiftLintPlugin build-tool plugin to themselves. Its prebuild command
# declares an Output directory it never creates, so Xcode reports
# "Running SwiftLint for ..." as a failed command on every build even
# though the lint passes. Linting vendored packages is their business, and
# the plugin skips itself when this is set. Pcode's own Swift is unaffected.
run_xcodebuild() {
    action=$1
    shift
    # shellcheck disable=SC2086
    in_slot run_throttled env \
        -u CC -u CXX -u CFLAGS -u CXXFLAGS -u LDFLAGS \
        -u SDKROOT -u MACOSX_DEPLOYMENT_TARGET -u CONFIGURATION -u ARCHS \
        DISABLE_SWIFTLINT=1 \
        xcodebuild $action \
        -project app/macos/Pcode.xcodeproj \
        -scheme Pcode \
        -derivedDataPath "$derived" \
        -clonedSourcePackagesDirPath "$packages" \
        -disableAutomaticPackageResolution \
        -skipPackagePluginValidation \
        ${build_jobs:+-jobs "$build_jobs"} \
        $xcode_settings \
        "$@"
}

# COMPILER_INDEX_STORE_ENABLE=NO: nothing reads the index (no one opens the
# project in Xcode from these builds), and writing it slows every compile.
# Leave Xcode's compilation cache off: it made one-line test edits recompile
# every test file (dev/dependencies.md).
xcode_settings="COMPILER_INDEX_STORE_ENABLE=NO"
# On fresh CI VMs DerivedData has new inodes so llbuild always starts cold;
# opt into Xcode's content-addressed cache there instead (stored in
# DerivedData/CompilationCache.noindex, capped at 2 GB).
if [ "${PCODE_COMPILATION_CACHE:-0}" = 1 ]; then
    xcode_settings="$xcode_settings COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_LIMIT_SIZE=2048"
fi

# Checkouts with the same package pins share one SwiftPM checkout directory.
# It is keyed by the pins, or a checkout with other pins would swap sources
# under a running build. Resolve under a lock (two first builds at once would
# collide on its git checkouts), then build without resolving again.
# The flag holds the committed pins: Package.resolved's originHash covers the
# checkout's path (through the local Deps package), so anywhere but where it
# was written Xcode would drop the pins and float transitive packages.
# PCODE_UPDATE_PACKAGES=1 lets it re-resolve after a Deps/Package.swift edit,
# in a directory of this checkout's own.
pins=app/macos/Pcode.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
packages_root="$HOME/Library/Caches/pcode/swift-packages"
if [ "${PCODE_UPDATE_PACKAGES:-0}" = 1 ]; then
    pins_flag=""
    packages="$packages_root/update-$(printf '%s' "$repo" | shasum -a 1 | cut -c1-12)"
else
    pins_flag="-onlyUsePackageVersionsFromResolvedFile"
    packages="$packages_root/$(shasum -a 1 < "$pins" | cut -c1-12)"
fi
mkdir -p "$packages"
touch "$packages"
find "$packages_root" -mindepth 1 -maxdepth 1 -type d -mtime +30 -exec rm -rf {} +
if [ "${PCODE_UPDATE_PACKAGES:-0}" = 1 ] || [ ! -f "$packages/.resolved" ]; then
    pkglock="$packages.lock"
    while ! mkdir "$pkglock" 2>/dev/null; do
        holder=$(cat "$pkglock/pid" 2>/dev/null || true)
        if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
            rm -rf "$pkglock"
        elif [ -z "$holder" ] && [ -z "$(find "$pkglock" -maxdepth 0 -mmin -1 2>/dev/null)" ]; then
            rm -rf "$pkglock"
        else
            sleep 1
        fi
    done
    echo $$ > "$pkglock/pid"
    if [ "${PCODE_UPDATE_PACKAGES:-0}" = 1 ] || [ ! -f "$packages/.resolved" ]; then
        # shellcheck disable=SC2086
        in_slot run_throttled env -u CC -u CXX -u SDKROOT DISABLE_SWIFTLINT=1 \
            xcodebuild -resolvePackageDependencies -quiet $pins_flag \
            -project app/macos/Pcode.xcodeproj -scheme Pcode \
            -clonedSourcePackagesDirPath "$packages" || { rm -rf "$pkglock"; exit 1; }
        touch "$packages/.resolved"
    fi
    rm -rf "$pkglock"
fi
[ "${PCODE_UPDATE_PACKAGES:-0}" != 1 ] || cp "$src/$pins" "$pins"

if [ "$mode" = "test" ]; then
    # xcodebuild passes only TEST_RUNNER_-prefixed variables (prefix stripped) to
    # the test host. PCODE_TESTS_VISIBLE=1 shows test windows on the main screen
    # instead of the virtual display (Tests/TestDisplay.swift).
    if [ -n "${PCODE_TESTS_VISIBLE:-}" ]; then
        export TEST_RUNNER_PCODE_TESTS_VISIBLE="$PCODE_TESTS_VISIBLE"
    fi
    # The PcodeTests target leaves out every test file but these, when given.
    if [ -n "$test_sources" ]; then
        set -- "PCODE_TESTS_LEFT_OUT=*.swift" "PCODE_TESTS_COMPILED=$test_sources" "$@"
    fi
    run_xcodebuild test -configuration Debug "$@"
    exit 0
fi

quiet_flag=""
[ "${PCODE_XCODE_VERBOSE:-0}" = 1 ] || quiet_flag="-quiet"
arch_flag=""
if [ "$config" = release ]; then
    # GhosttyKit is this machine's arch unless ZIG_FLAGS asks for universal.
    case " ${ZIG_FLAGS:-} " in
        *" -Dxcframework-target=universal "*) ;;
        *) arch_flag="-arch $(uname -m)" ;;
    esac
fi

# shellcheck disable=SC2086
run_xcodebuild build -configuration "$configuration" $arch_flag $quiet_flag
built="$derived/Build/Products/$configuration/Pcode.app"
[ -d "$built" ] || { echo "error: no $built after the build" >&2; exit 1; }
echo "built $built ($config)"

if [ -n "$(git status --porcelain -- "$pins")" ]; then
    echo "note: the Swift package pins changed; review the versions and commit $pins" >&2
fi

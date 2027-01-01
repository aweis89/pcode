#!/bin/sh
# Build the iPhone app (app/ios) and run or test it in the simulator, or on an iPhone or iPad.
#
#   ios.sh run    build, install and launch it, connected to `pcode mobile` on this Mac
#   ios.sh device   sign it, install it on paired iPhones and iPads and launch it, connected to
#                 `pcode mobile` through `tailscale serve` (dev/ios.md)
#   ios.sh test   run its unit tests, locally unless PCODE_BUILD_ON requests GitHub.
#                 ONLY=<Suite> or ONLY='<Suite>/<test>()' runs just that, always locally
#   ios.sh ui-test   tap through it against PCODE_MOBILE_URL. It sends messages to
#                 the first session listed: use a throwaway one (dev/ios.md)
#
# PCODE_IOS_DEVICE names the simulator (default: a booted iPhone, else the first one)
# or a single iPhone/iPad (default: all reachable paired devices). PCODE_IOS_TEAM is the signing team (default: the only one in Xcode).
# PCODE_IOS_CONFIG sets the build configuration for `device` (default: Release; set Debug when debugging on device).
# PCODE_MOBILE_URL is the address the app gets (ws://HOST:PORT) in place of the usual one,
# and PCODE_MOBILE_OPEN a session id to open.
set -eu

cd "$(dirname "$0")/../ios"
command=${1:-run}
# Per checkout, so two worktrees never build into each other.
derived="$HOME/Library/Caches/pcode/ios-build/$(pwd | shasum | cut -c1-12)"

# What connects the app, once and within minutes: `pcode mobile link`, at the address $1 if given.
mobile_link() {
    if [ -n "$1" ]; then
        answer=$(pcode mobile link --url "$1") || true
    else
        answer=$(pcode mobile link) || true
    fi
    printf '%s' "$answer" | python3 -I -c '
import json, sys
text = sys.stdin.read()
answer = json.loads(text) if text.startswith("{") else {}
if not answer.get("link"):
    sys.exit(answer.get("error") or "`pcode mobile link` did not answer. Is pcode up to date?")
print(answer["link"])'
}

if [ "$command" = device ]; then
    listing=$(mktemp)
    targets=$(mktemp)
    launch_log=$(mktemp)
    trap 'rm -f "$listing" "$targets" "$launch_log"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    xcrun devicectl list devices --quiet --json-output "$listing" >/dev/null
    python3 -I -c '
import json, sys
wanted, found = sys.argv[2], {}
for device in json.load(open(sys.argv[1]))["result"]["devices"]:
    hardware = device.get("hardwareProperties", {})
    connection = device.get("connectionProperties", {})
    udid = hardware.get("udid")
    raw_name = device.get("deviceProperties", {}).get("name") or ""
    name = " ".join(raw_name.split()) or udid
    if (udid and hardware.get("reality") != "simulated" and hardware.get("deviceType") in ("iPhone", "iPad")
            and connection.get("pairingState") == "paired"
            and connection.get("tunnelState") != "unavailable"
            and wanted in ("", raw_name, name, udid)):
        key = (
            connection.get("tunnelState") != "connected",
            connection.get("transportType") != "wired",
            name,
            udid,
        )
        prev = found.get(udid)
        if prev is None or key < prev:
            found[udid] = key
if not found:
    sys.exit("No paired iPhone or iPad" + (f" called {wanted}" if wanted else "") + ". Connect it and tap Trust.")
if wanted and len(found) > 1:
    choices = ", ".join(f"{udid} ({name})" for _, _, name, udid in sorted(found.values()))
    sys.exit(f"Several devices match {wanted}. Set PCODE_IOS_DEVICE to a UDID: {choices}")
for _, _, name, udid in sorted(found.values()):
    print(f"{udid}\t{name}")
' "$listing" "${PCODE_IOS_DEVICE:-}" > "$targets"
    team=${PCODE_IOS_TEAM:-$(defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier 2>/dev/null |
        sed -n 's/.*teamID = "\{0,1\}\([A-Z0-9]*\).*/\1/p' | sort -u)}
    case $team in
    "") echo "Sign in to Xcode (Settings > Apple Accounts), or set PCODE_IOS_TEAM." >&2; exit 1 ;;
    # Signing registers the phone with the team, so never guess between two.
    *[!A-Z0-9]*) echo "Xcode has several teams. Set PCODE_IOS_TEAM to one of:" $team >&2; exit 1 ;;
    esac
    [ -z "${PCODE_MOBILE_OPEN:-}" ] || export DEVICECTL_CHILD_PCODE_MOBILE_OPEN="$PCODE_MOBILE_OPEN"
    config=${PCODE_IOS_CONFIG:-Release}
    case $config in
    Debug) extra_flags="" ;;
    Release) extra_flags="SWIFT_ACTIVE_COMPILATION_CONDITIONS=PCODE_LOCAL_INSTALL" ;;
    *) echo "PCODE_IOS_CONFIG must be Debug or Release (got $config)." >&2; exit 2 ;;
    esac
    count=$(wc -l < "$targets" | tr -d ' ')
    failed=0
    tab=$(printf '\t')
    while IFS="$tab" read -r phone name <&3; do
        [ "$count" -le 1 ] || printf '==> %s (%s)\n' "$name" "$phone"
        # shellcheck disable=SC2086
        if ! xcodebuild -project PcodeMobile.xcodeproj -scheme PcodeMobile -configuration "$config" -quiet \
            -destination "platform=iOS,id=$phone" -derivedDataPath "$derived" \
            -allowProvisioningUpdates -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM="$team" \
            $extra_flags build; then
            printf 'Build failed for %s (%s).\n' "$name" "$phone" >&2
            failed=1
            continue
        fi
        if ! xcrun devicectl device install app --device "$phone" \
            "$derived/Build/Products/${config}-iphoneos/PcodeMobile.app"; then
            printf 'Install failed for %s (%s).\n' "$name" "$phone" >&2
            failed=1
            continue
        fi
        # Made last, as it soon expires. devicectl hands DEVICECTL_CHILD_* to the app, which keeps
        # the link out of its arguments.
        if ! link=$(mobile_link "${PCODE_MOBILE_URL:-}"); then
            printf 'Installed on %s (%s), but could not get a mobile link.\n' "$name" "$phone" >&2
            failed=1
            continue
        fi
        if DEVICECTL_CHILD_PCODE_MOBILE_LINK=$link \
            xcrun devicectl device process launch --terminate-existing --device "$phone" com.pcode.mobile \
            >"$launch_log" 2>&1; then
            cat "$launch_log"
        elif grep -Eq 'BSErrorCodeDescription = Locked|not, or could not be, unlocked' "$launch_log"; then
            printf '%s is locked; app installed, not launched.\n' "$name"
        else
            cat "$launch_log" >&2
            printf 'Launch failed for %s (%s).\n' "$name" "$phone" >&2
            failed=1
            continue
        fi
    done 3< "$targets"
    exit "$failed"
fi

if [ "$command" = test ] && [ -z "${PCODE_IOS_DEVICE:-}${ONLY:-}" ]; then
    rc=0
    /usr/bin/python3 ../scripts/remote_mac.py ios-test || rc=$?
    [ "$rc" = 75 ] || exit "$rc"
fi

# Share the Mac build queue even when testing on a specific simulator.
if [ "$command" = test ]; then
    repo=$(cd ../.. && pwd)
    . ../scripts/build_queue.sh
    wait_turn "$slots_root" "$slot_count" "a build slot"
    trap 'rm -f "$slots_root/$slot/owner"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    # A surviving xcodebuild still owns this slot even if this shell dies.
    printf '%s\n' "$derived" > "$slots_root/$slot/ios-derived"
fi

device=$(xcrun simctl list devices available --json | python3 -I -c '
import json, sys
wanted = sys.argv[1]
phones = [d for runtime in json.load(sys.stdin)["devices"].values() for d in runtime
          if wanted in (d["name"], d["udid"]) or not wanted and d["name"].startswith("iPhone")]
phones.sort(key=lambda d: d["state"] != "Booted")
print(phones[0]["udid"] if phones else "")
' "${PCODE_IOS_DEVICE:-}")
if [ -z "$device" ]; then
    echo "No such simulator. Install iOS with: xcodebuild -downloadPlatform iOS" >&2
    exit 1
fi

build() {
    xcodebuild -project PcodeMobile.xcodeproj -scheme PcodeMobile -quiet \
        -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$derived" "$@"
}

case $command in
test)
    # Booted first, so its first minutes of work don't run into the tests' time limits.
    xcrun simctl bootstatus "$device" -b >/dev/null
    rm -rf "$derived/tests.xcresult"
    rc=0
    # Collecting diagnostics after a failure takes ten minutes and nobody reads them.
    build test "-only-testing:PcodeMobileTests${ONLY:+/$ONLY}" -collect-test-diagnostics never \
        -resultBundlePath "$derived/tests.xcresult" || rc=$?
    # `-quiet` names the tests that failed, but not why.
    [ "$rc" = 0 ] || xcrun xcresulttool get test-results summary --path "$derived/tests.xcresult" |
        grep -E '"(failureText|testIdentifierString)"' || true
    # A name that matches nothing passes.
    if [ "$rc" = 0 ] && [ -n "${ONLY:-}" ] &&
        xcrun xcresulttool get test-results summary --path "$derived/tests.xcresult" |
        grep -Eq '"totalTestCount" : 0,?$'; then
        echo "No test matches ONLY=$ONLY" >&2
        rc=1
    fi
    exit "$rc"
    ;;
ui-test)
    : "${PCODE_MOBILE_URL:?}"
    build build-for-testing
    # Made last, as it soon expires. xcodebuild hands TEST_RUNNER_* to the tests, without the prefix.
    TEST_RUNNER_PCODE_MOBILE_LINK=$(mobile_link "$PCODE_MOBILE_URL")
    export TEST_RUNNER_PCODE_MOBILE_LINK
    build test-without-building "-only-testing:PcodeMobileUITests${ONLY:+/SessionUITests/$ONLY}"
    ;;
run)
    build build
    xcrun simctl bootstatus "$device" -b >/dev/null
    xcrun simctl install "$device" "$derived/Build/Products/Debug-iphonesimulator/PcodeMobile.app"
    # simctl hands SIMCTL_CHILD_* to the app, which keeps the link out of its arguments.
    SIMCTL_CHILD_PCODE_MOBILE_LINK=$(mobile_link "${PCODE_MOBILE_URL:-ws://127.0.0.1:8790}")
    export SIMCTL_CHILD_PCODE_MOBILE_LINK
    [ -z "${PCODE_MOBILE_OPEN:-}" ] || export SIMCTL_CHILD_PCODE_MOBILE_OPEN="$PCODE_MOBILE_OPEN"
    xcrun simctl launch --terminate-running-process "$device" com.pcode.mobile
    echo "Simulator: $device"
    ;;
*)
    echo "usage: ios.sh run|device|test|ui-test" >&2
    exit 2
    ;;
esac

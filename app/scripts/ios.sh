#!/bin/sh
# Build the iPhone app (app/ios) and run or test it in the simulator, or on an iPhone.
#
#   ios.sh run    build, install and launch it, connected to `pcode mobile` on this Mac
#   ios.sh device   sign it, install it on a paired iPhone and launch it, connected to
#                 `pcode mobile` through `tailscale serve` (dev/ios.md)
#   ios.sh test   run its unit tests, on one of GitHub's Macs if one is free (remote_mac.py)
#   ios.sh ui-test   tap through it against PCODE_MOBILE_URL. It sends messages to
#                 the first session listed: use a throwaway one (dev/ios.md)
#
# PCODE_IOS_DEVICE names the simulator (default: a booted iPhone, else the first one)
# or the iPhone. PCODE_IOS_TEAM is the signing team (default: the only one in Xcode).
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
    trap 'rm -f "$listing"' EXIT
    xcrun devicectl list devices --quiet --json-output "$listing" >/dev/null
    phone=$(python3 -I -c '
import json, sys
wanted, found = sys.argv[2], {}
for device in json.load(open(sys.argv[1]))["result"]["devices"]:
    hardware, connection = device["hardwareProperties"], device["connectionProperties"]
    name = device["deviceProperties"].get("name")
    if (hardware.get("reality") != "simulated" and hardware.get("deviceType") == "iPhone"
            and connection.get("pairingState") == "paired"
            and connection.get("tunnelState") != "unavailable"
            and wanted in ("", name, hardware["udid"])):
        found[hardware["udid"]] = name
if len(found) > 1:
    sys.exit(f"Several iPhones are connected. Set PCODE_IOS_DEVICE to one of: {found}")
if not found:
    sys.exit("No paired iPhone" + (f" called {wanted}" if wanted else "") + ". Connect it and tap Trust.")
print(*found)
' "$listing" "${PCODE_IOS_DEVICE:-}")
    team=${PCODE_IOS_TEAM:-$(defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier 2>/dev/null |
        sed -n 's/.*teamID = "\{0,1\}\([A-Z0-9]*\).*/\1/p' | sort -u)}
    case $team in
    "") echo "Sign in to Xcode (Settings > Apple Accounts), or set PCODE_IOS_TEAM." >&2; exit 1 ;;
    # Signing registers the phone with the team, so never guess between two.
    *[!A-Z0-9]*) echo "Xcode has several teams. Set PCODE_IOS_TEAM to one of:" $team >&2; exit 1 ;;
    esac
    xcodebuild -project PcodeMobile.xcodeproj -scheme PcodeMobile -quiet \
        -destination "platform=iOS,id=$phone" -derivedDataPath "$derived" \
        -allowProvisioningUpdates -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM="$team" build
    xcrun devicectl device install app --device "$phone" \
        "$derived/Build/Products/Debug-iphoneos/PcodeMobile.app"
    [ -z "${PCODE_MOBILE_OPEN:-}" ] || export DEVICECTL_CHILD_PCODE_MOBILE_OPEN="$PCODE_MOBILE_OPEN"
    # Made last, as it soon expires. devicectl hands DEVICECTL_CHILD_* to the app, which keeps
    # the link out of its arguments.
    link=$(mobile_link "${PCODE_MOBILE_URL:-}")
    DEVICECTL_CHILD_PCODE_MOBILE_LINK=$link \
        xcrun devicectl device process launch --terminate-existing --device "$phone" com.pcode.mobile
    exit
fi

if [ "$command" = test ] && [ -z "${PCODE_IOS_DEVICE:-}" ]; then
    rc=0
    /usr/bin/python3 ../scripts/remote_mac.py ios-test || rc=$?
    [ "$rc" = 75 ] || exit "$rc"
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

# On GitHub's Macs a booted simulator can keep the machine at a load of 300 for good, until the
# tests crawl or the job runs out of time (github.com/actions/runner-images/issues/15553). So
# switch off services the tests don't use, and wait for the load to fall. Remove this once
# their image is fixed.
settle() {
    echo "booted: load $(sysctl -n vm.loadavg)"
    for service in appstored assistant_cdmd assistantd biomed biomesyncd chronod cloudd contactsd \
        diagnosticextensionsd findmy.findmylocated gamed generativeexperiencesd geod healthd homed \
        intelligenceplatformd itunescloudd itunesstored modelcatalogd parsec-fbf parsecd passd \
        photoanalysisd remindd searchd siri.context.service siriactionsd siriinferenced \
        siriknowledged suggestd triald weatherd; do
        for action in disable bootout; do
            xcrun simctl spawn "$device" launchctl "$action" "system/com.apple.$service" >/dev/null 2>&1 || true
        done
    done
    tries=0
    while [ "$(sysctl -n vm.loadavg | awk '{print int($2)}')" -ge 30 ] && [ "$tries" -lt 20 ]; do
        tries=$((tries + 1))
        sleep 15
    done
    echo "settled: load $(sysctl -n vm.loadavg)"
}

case $command in
test)
    # Built before booting: a simulator's first minutes leave little of a small Mac for compiling.
    build build-for-testing
    # Booted before testing, so those minutes don't run into the tests' time limits.
    xcrun simctl bootstatus "$device" -b >/dev/null
    [ -z "${CI:-}" ] || settle
    rm -rf "$derived/tests.xcresult"
    rc=0
    # Collecting diagnostics after a failure takes ten minutes and nobody reads them.
    build test-without-building -only-testing:PcodeMobileTests -collect-test-diagnostics never \
        -resultBundlePath "$derived/tests.xcresult" || rc=$?
    # `-quiet` names the tests that failed, but not why.
    [ "$rc" = 0 ] || xcrun xcresulttool get test-results summary --path "$derived/tests.xcresult" |
        grep -E '"(failureText|testIdentifierString)"' || true
    exit "$rc"
    ;;
ui-test)
    : "${PCODE_MOBILE_URL:?}"
    build build-for-testing
    # Made last, as it soon expires. xcodebuild hands TEST_RUNNER_* to the tests, without the prefix.
    TEST_RUNNER_PCODE_MOBILE_LINK=$(mobile_link "$PCODE_MOBILE_URL")
    export TEST_RUNNER_PCODE_MOBILE_LINK
    build test-without-building -only-testing:PcodeMobileUITests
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

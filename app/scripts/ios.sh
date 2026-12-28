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
# PCODE_MOBILE_URL and PCODE_MOBILE_OPEN (a session id to open) pass through to the app.
set -eu

cd "$(dirname "$0")/../ios"
command=${1:-run}
# Per checkout, so two worktrees never build into each other.
derived="$HOME/Library/Caches/pcode/ios-build/$(pwd | shasum | cut -c1-12)"

token_file="${XDG_STATE_HOME:-$HOME/.local/state}/pcode/mobile-token"
need_token() {
    if [ ! -s "$token_file" ]; then
        echo "Start \`pcode mobile\` first; it makes the app's token." >&2
        exit 1
    fi
}

if [ "$command" = device ]; then
    need_token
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
    url=${PCODE_MOBILE_URL:-}
    if [ -z "$url" ]; then
        # Its command line can refuse (it wants an administrator) while the VPN is up.
        host=$(tailscale status --json 2>/dev/null | python3 -I -c '
import json, sys
text = sys.stdin.read()
status = json.loads(text) if text.lstrip().startswith("{") else {}
print(status["Self"]["DNSName"].rstrip(".") if status.get("BackendState") == "Running" else "")' || true)
        if [ -n "$host" ]; then
            url="ws://$host:8790"
        else
            # Phone access remembers the address that last worked, and checks it.
            url=$(pcode mobile status 2>/dev/null | python3 -I -c '
import json, sys
text = sys.stdin.read()
reach = json.loads(text)["reach"] if text.lstrip().startswith("{") else {}
print(reach["url"] if reach.get("ready") else "")' || true)
        fi
        [ -n "$url" ] || { echo "Could not find this Mac's Tailscale address. Start Tailscale and turn on Phone access (\`pcode mobile on\`), or set PCODE_MOBILE_URL=ws://NAME.ts.net:8790." >&2; exit 1; }
    fi
    xcodebuild -project PcodeMobile.xcodeproj -scheme PcodeMobile -quiet \
        -destination "platform=iOS,id=$phone" -derivedDataPath "$derived" \
        -allowProvisioningUpdates -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM="$team" build
    xcrun devicectl device install app --device "$phone" \
        "$derived/Build/Products/Debug-iphoneos/PcodeMobile.app"
    [ -z "${PCODE_MOBILE_OPEN:-}" ] || export DEVICECTL_CHILD_PCODE_MOBILE_OPEN="$PCODE_MOBILE_OPEN"
    # devicectl hands DEVICECTL_CHILD_* to the app, which keeps the token out of its arguments.
    DEVICECTL_CHILD_PCODE_MOBILE_TOKEN=$(cat "$token_file") DEVICECTL_CHILD_PCODE_MOBILE_URL=$url \
        DEVICECTL_CHILD_PCODE_MOBILE_NAME=$(scutil --get ComputerName) \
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

case $command in
test)
    # Booted first, so its first minutes of work don't run into the tests' time limits.
    xcrun simctl bootstatus "$device" -b >/dev/null
    rm -rf "$derived/tests.xcresult"
    rc=0
    # Collecting diagnostics after a failure takes ten minutes and nobody reads them.
    build test -only-testing:PcodeMobileTests -collect-test-diagnostics never \
        -resultBundlePath "$derived/tests.xcresult" || rc=$?
    # `-quiet` names the tests that failed, but not why.
    [ "$rc" = 0 ] || xcrun xcresulttool get test-results summary --path "$derived/tests.xcresult" |
        grep -E '"(failureText|testIdentifierString)"' || true
    exit "$rc"
    ;;
ui-test)
    : "${PCODE_MOBILE_URL:?}" "${PCODE_MOBILE_TOKEN:?}"
    # xcodebuild hands TEST_RUNNER_* to the tests, without the prefix.
    TEST_RUNNER_PCODE_MOBILE_URL=$PCODE_MOBILE_URL TEST_RUNNER_PCODE_MOBILE_TOKEN=$PCODE_MOBILE_TOKEN \
        build test -only-testing:PcodeMobileUITests
    ;;
run)
    need_token
    build build
    xcrun simctl bootstatus "$device" -b >/dev/null
    xcrun simctl install "$device" "$derived/Build/Products/Debug-iphonesimulator/PcodeMobile.app"
    # simctl hands SIMCTL_CHILD_* to the app, which keeps the token out of its arguments.
    SIMCTL_CHILD_PCODE_MOBILE_TOKEN=$(cat "$token_file")
    export SIMCTL_CHILD_PCODE_MOBILE_TOKEN
    [ -z "${PCODE_MOBILE_URL:-}" ] || export SIMCTL_CHILD_PCODE_MOBILE_URL="$PCODE_MOBILE_URL"
    [ -z "${PCODE_MOBILE_OPEN:-}" ] || export SIMCTL_CHILD_PCODE_MOBILE_OPEN="$PCODE_MOBILE_OPEN"
    xcrun simctl launch --terminate-running-process "$device" com.pcode.mobile
    echo "Simulator: $device"
    ;;
*)
    echo "usage: ios.sh run|device|test|ui-test" >&2
    exit 2
    ;;
esac

#!/bin/sh
# Build the iPhone app (app/ios) and run or test it in the simulator.
#
#   ios.sh run    build, install and launch it, connected to `pcode mobile` on this Mac
#   ios.sh test   run its unit tests
#
# PCODE_IOS_DEVICE names the simulator (default: a booted iPhone, else the first one).
# PCODE_MOBILE_URL and PCODE_MOBILE_OPEN (a session id to open) pass through to the app.
set -eu

cd "$(dirname "$0")/../ios"
command=${1:-run}
# Per checkout, so two worktrees never build into each other.
derived="$HOME/Library/Caches/pcode/ios-build/$(pwd | shasum | cut -c1-12)"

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
    build test
    ;;
run)
    token_file="${XDG_STATE_HOME:-$HOME/.local/state}/pcode/mobile-token"
    if [ ! -s "$token_file" ]; then
        echo "Start \`pcode mobile\` first; it makes the app's token." >&2
        exit 1
    fi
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
    echo "usage: ios.sh run|test" >&2
    exit 2
    ;;
esac

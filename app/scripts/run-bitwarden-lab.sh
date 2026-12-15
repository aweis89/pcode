#!/bin/sh
# Copied next to the dev build by bitwarden-lab.sh. Reuse only this lab's state.
set -eu
umask 077
cd "$(dirname "$0")"
lab=$(pwd -P)
app="$lab/PcodeVaultLab.app"
id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
case "$id" in
    com.pcode.terminal.bitwarden-lab-*) ;;
    *) printf 'Refusing to run a non-lab build.\n' >&2; exit 1 ;;
esac
mkdir -p state config hosts sessions
set --
if [ "${PCODE_BACKGROUND_LAUNCH+x}" = x ]; then
    set -- PCODE_BACKGROUND_LAUNCH=1
fi
# No inherited vault, provider, model or debug environment. The dedicated app
# identifier isolates UserDefaults, WebKit and the browser extension directory.
exec /usr/bin/env -i HOME="$HOME" USER="$(id -un)" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    XDG_STATE_HOME="$lab/state" XDG_CONFIG_HOME="$lab/config" \
    PCODE_CONFIG_DIR="$lab/config/pcode" PCODE_HOST_DIR="$lab/hosts" \
    PCODE_SESSION_DIR="$lab/sessions" PCODE_COMMAND=/usr/bin/false \
    "$@" "$app/Contents/MacOS/ghostty" >/dev/null 2>&1

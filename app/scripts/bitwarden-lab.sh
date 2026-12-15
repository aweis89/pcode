#!/bin/sh
# Build a new independent browser-only experiment, never a production install.
set -eu
umask 077
cd "$(dirname "$0")/../.."
mkdir -p tmp
lab=$(mktemp -d "$(cd tmp && pwd -P)/bitwarden-lab.XXXXXXXX")
id="com.pcode.terminal.bitwarden-lab-$(uuidgen | tr '[:upper:]' '[:lower:]')"
archive=bit-dist-firefox-2026.11.1.zip
curl -fsSL --proto '=https' --proto-redir '=https' "https://github.com/bitwarden/clients/releases/download/browser-v2026.11.1/$archive" -o "$lab/$archive"
(cd "$lab" && printf '%s  %s\n' a3f23b7c8677f7d6a014407e913448e52ca10e638955918fa6395a48dd87566a "$archive" | shasum -a 256 -c -)
APP_NAME=PcodeVaultLab BUNDLE_ID="$id" app/scripts/build.sh --out "$lab/PcodeVaultLab.app" --debug
cp app/scripts/run-bitwarden-lab.sh "$lab/Launch.command"
chmod 700 "$lab/Launch.command"
printf 'Disposable accounts only. Launch from %s/Launch.command\n' "$lab"

#!/bin/sh
# Print the SHA-1 of this machine's own code signing certificate, making it on
# first use.
#
# macOS ties privacy permissions (Accessibility, Screen Recording, ...) to an
# app's signature. An ad-hoc signature names one exact build, so every rebuild
# loses them; one signed with a certificate is recognised by that certificate.
# Self-signed is enough: nothing has to trust it.
#
# The key has a keychain of its own, off the search list, so codesign never asks
# for the login password. Its password is no secret: like an unencrypted SSH key,
# the key is only as private as this user's files. Deleting the keychain means
# granting Pcode's permissions again.
#
# Usage: app/scripts/local-identity.sh <keychain>
# Exits 3 where codesign can't use a keychain off the search list (older macOS).
set -eu

keychain=$1
password=pcode
name="Pcode Local Signing"

identity() {
    security find-identity -p codesigning "$keychain" | awk -v name="\"$name\"" 'index($0, name) { print $2; exit }'
}

if [ ! -e "$keychain" ]; then
    echo "making a local signing certificate in $keychain" >&2
    umask 077
    work=$(mktemp -d "${TMPDIR:-/tmp}/pcode-signing.XXXXXX")
    made=0
    cleanup() {
        rm -rf "$work"
        [ "$made" = 1 ] || security delete-keychain "$keychain" >/dev/null 2>&1 || true
    }
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    cat > "$work/cert.cnf" <<EOF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $name
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
    # The system's openssl: a newer one writes a PKCS#12 that security can't read.
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$work/cert.cnf" \
        -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
    /usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" \
        -out "$work/identity.p12" -passout "pass:$password"
    security create-keychain -p "$password" "$keychain"
    security import "$work/identity.p12" -k "$keychain" -P "$password" -T /usr/bin/codesign >/dev/null
    # Without this, codesign asks for the keychain's password in a dialog.
    security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null
    made=1
fi

security unlock-keychain -p "$password" "$keychain"
security set-keychain-settings "$keychain" # no auto-lock
sha=$(identity)
if [ -z "$sha" ]; then
    echo "error: no \"$name\" certificate in $keychain; delete that file to make a new one" >&2
    echo "       (Pcode's privacy permissions then have to be granted again)" >&2
    exit 1
fi
probe=$(mktemp "${TMPDIR:-/tmp}/pcode-signing-probe.XXXXXX")
cp /bin/echo "$probe"
if ! error=$(codesign --force --keychain "$keychain" --sign "$sha" "$probe" 2>&1); then
    rm -f "$probe"
    echo "$error" >&2
    case "$error" in *"no identity found"*) exit 3 ;; *) exit 1 ;; esac
fi
rm -f "$probe"
echo "$sha"

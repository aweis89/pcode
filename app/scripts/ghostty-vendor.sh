#!/bin/sh
# Merge an upstream Ghostty bump into the Swift vendored in app/macos/Ghostty.
#
#   app/scripts/ghostty-vendor.sh <new upstream commit>
#
# app/macos/Ghostty holds the part of upstream's macos/Sources that Pcode.app
# compiles (the terminal surface layer: Sources/Ghostty, Sources/Helpers and a
# few files from Sources/Features), with pcode's edits on top. For every file
# this three-way merges upstream's change between app/ghostty.lock and the new
# commit into pcode's copy (`git merge-file`), adds new upstream files under
# Sources/Ghostty and Sources/Helpers, and lists files upstream deleted.
# Conflicts are left in the files with markers, as `git merge` would.
#
# It does not touch app/ghostty.lock or the Zig patches: bump those as
# dev/ghostty-app-plan.md says (rebase the patches, `make app-lock`), then
# build and fix whatever the new upstream Swift needs.
set -eu
cd "$(dirname "$0")/../.."
new=${1:?usage: ghostty-vendor.sh <new upstream commit>}
old=$(tr -d '[:space:]' < app/ghostty.lock)
url="${GHOSTTY_URL:-https://github.com/ghostty-org/ghostty.git}"
vendor=app/macos/Ghostty

work=$(mktemp -d "${TMPDIR:-/tmp}/ghostty-vendor.XXXXXX")
trap 'rm -rf "$work"' EXIT
git clone --quiet --filter=blob:none --no-checkout "$url" "$work/up"
git -C "$work/up" fetch --quiet origin "$new"
new=$(git -C "$work/up" rev-parse FETCH_HEAD)
git -C "$work/up" fetch --quiet origin "$old"
if [ "$new" = "$old" ]; then
    echo "error: $new is already app/ghostty.lock; run this before make app-lock" >&2
    exit 1
fi

# Every vendored file maps to macos/Sources/<same relative path> upstream.
find "$vendor" -type f ! -name README.md | sort | while IFS= read -r ours; do
    rel=${ours#"$vendor"/}
    path="macos/Sources/$rel"
    if ! git -C "$work/up" cat-file -e "$new:$path" 2>/dev/null; then
        echo "deleted upstream: $rel (remove it, or keep it as pcode's own)"
        continue
    fi
    git -C "$work/up" show "$old:$path" > "$work/base" 2>/dev/null || : > "$work/base"
    git -C "$work/up" show "$new:$path" > "$work/theirs"
    if ! git merge-file -L pcode -L "$old" -L "$new" "$ours" "$work/base" "$work/theirs"; then
        echo "CONFLICT: $rel"
        : > "$work/conflict"
    fi
done

for dir in Ghostty Helpers; do
    git -C "$work/up" ls-tree -r --name-only "$new" "macos/Sources/$dir" | while IFS= read -r path; do
        rel=${path#macos/Sources/}
        [ -e "$vendor/$rel" ] && continue
        mkdir -p "$vendor/$(dirname "$rel")"
        git -C "$work/up" show "$new:$path" > "$vendor/$rel"
        echo "added from upstream: $rel"
    done
done

echo "merged upstream $old..$new into $vendor; resolve any CONFLICT above, then build"
[ ! -e "$work/conflict" ]

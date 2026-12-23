#!/bin/sh
# Tag origin's mainline as the next Pcode.app release and push the tag;
# .github/workflows/app.yml builds Pcode.app, creates the GitHub Release, and
# updates the Homebrew cask in aweis89/homebrew-tap.
#
#   make app-release                  # next patch: pcode-app-v0.3.0 -> pcode-app-v0.3.1
#   make app-release BUMP=minor       # pcode-app-v0.3.0 -> pcode-app-v0.4.0 (or BUMP=major)
#   make app-release VERSION=0.3.0    # an exact version (e.g. first tag, or 0.3.0rc1)
#
# Tags what origin has, never the local checkout, and refuses a commit whose
# ci or macos run didn't pass (FORCE=1 overrides). Pre-releases (0.3.0rc1) skip the
# Homebrew cask. YES=1 skips the confirmation.
set -eu

cd "$(git rev-parse --show-toplevel)"
git fetch --quiet --tags origin
upstream=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || echo origin/master)
commit=$(git rev-parse "$upstream")

latest=$(git tag -l 'pcode-app-v*' --sort=-v:refname | grep -E '^pcode-app-v[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)
if [ -n "${VERSION:-}" ]; then
	next=${VERSION#pcode-app-}
	next=${next#v}
elif [ -z "$latest" ]; then
	echo "no pcode-app-v* release tag yet; pass VERSION=x.y.z" >&2
	exit 1
else
	next=$(printf '%s\n' "${latest#pcode-app-v}" | awk -F. -v bump="${BUMP:-patch}" '
		bump == "major" { print $1 + 1 ".0.0"; next }
		bump == "minor" { print $1 "." $2 + 1 ".0"; next }
		bump == "patch" { print $1 "." $2 "." $3 + 1; next }
		{ exit 1 }') || { echo "BUMP must be major, minor or patch" >&2; exit 1; }
fi
tag="pcode-app-v$next"

if ! printf '%s\n' "$next" | grep -qE '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)((a|b|rc)[0-9]+)?$'; then
	echo "VERSION $next is not like 1.2.3 or 1.2.3rc1" >&2
	exit 1
fi
if [ -n "$latest" ] && [ "${FORCE:-}" != 1 ] &&
	[ "$(printf '%s\n%s\n' "${latest#pcode-app-v}" "$next" | sort -V | tail -n 1)" != "$next" ]; then
	echo "$tag is not newer than $latest; FORCE=1 to release it anyway" >&2
	exit 1
fi

if git rev-parse --quiet --verify "refs/tags/$tag" >/dev/null; then
	echo "$tag already exists" >&2
	exit 1
fi
if [ -n "$latest" ] && [ "$(git rev-parse "$latest^{commit}")" = "$commit" ]; then
	echo "$upstream is already released as $latest" >&2
	exit 1
fi

if command -v gh >/dev/null 2>&1; then
	ci=
	for workflow in ci macos; do
		result=$(gh run list --commit "$commit" --workflow "$workflow" --json status,conclusion \
			--jq '.[0] | if . == null then "none" elif .conclusion == "" then .status else .conclusion end' 2>/dev/null || echo unknown)
		[ "$result" = success ] || ci="$ci${ci:+, }$workflow: $result"
	done
	ci=${ci:-success}
else
	ci="unknown (no gh)"
fi
if [ "$ci" != success ] && [ "${FORCE:-}" != 1 ]; then
	echo "CI for $(git rev-parse --short "$commit") is '$ci', not success; FORCE=1 to release anyway" >&2
	exit 1
fi

echo "Release $tag at $upstream ($(git rev-parse --short "$commit"), CI: $ci)"
if [ -n "$latest" ]; then
	changes=$(git log --oneline --no-merges "$latest..$commit" -- app/)
	if [ -n "$changes" ]; then
		echo "App changes since $latest:"
		printf '%s\n' "$changes" | sed 's/^/  /'
	else
		echo "No changes under app/ since $latest."
	fi
fi
if [ "${YES:-}" != 1 ]; then
	printf 'Tag and push %s? [y/N] ' "$tag"
	read -r answer || answer=
	[ "$answer" = y ] || [ "$answer" = Y ] || { echo "aborted"; exit 1; }
fi

git tag -a "$tag" -m "Pcode.app $next" "$commit"
git push --quiet origin "refs/tags/$tag"
echo "Pushed $tag. Follow the release: gh run list --workflow app --limit 1"

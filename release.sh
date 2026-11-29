#!/usr/bin/env bash
# Cut a release end to end: an AI reads the commits since the last tag, picks
# the semver bump and writes the notes; then build, notarize, update
# CHANGELOG.md, commit, tag, push and publish the GitHub release.
# Overrides: BUMP=patch|minor|major or VERSION=x.y.z skip the AI's bump;
# AI="codex exec" swaps the model CLI (any command taking a prompt argument).
set -euo pipefail
cd "$(dirname "$0")"
PLIST=macos/Info.plist
AI="${AI:-claude -p}"
die() { echo "$*" >&2; exit 1; }

command -v gh >/dev/null || die "gh is not installed"
[[ -z "$(git status --porcelain)" ]] || die "working tree is dirty"
[[ "$(git branch --show-current)" == main ]] || die "not on main"
git fetch -q origin main
[[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || die "main is not in sync with origin"

latest=$(git tag --list 'v*' --sort=-v:refname | head -1)
range=${latest:+$latest..}HEAD
latest=${latest#v}; latest=${latest:-0.0.0}
log=$(git log --no-merges --format='* %s%n%b' "$range")
[[ -n "$log" ]] || die "no commits since v$latest"

echo "==> asking $AI for bump + notes ($(git rev-list --count --no-merges "$range") commits since v$latest)"
out=$($AI "You write release notes for Katalog, a native macOS ebook manager.
Current version: $latest. Commits since then follow.

Reply with ONLY this, no preamble or code fences:
line 1: exactly one word, the semantic-version bump: major, minor or patch.
  Below 1.0.0 never answer major: user-visible features or breaking changes
  are minor, fixes only are patch.
line 2: empty.
Then the release notes in Markdown for end users: '### Added', '### Changed',
'### Fixed' sections (omit empty ones), one terse bullet per user-visible change,
merging related commits. Skip refactors, tests, build and release tooling.

Commits:
$log" </dev/null)
kind=$(head -1 <<<"$out" | tr -d '[:space:]*`' | tr '[:upper:]' '[:lower:]')
notes=$(tail -n +3 <<<"$out")
[[ -n "$notes" ]] || die "AI returned no notes: $out"

bump() { local ma mi pa; IFS=. read -r ma mi pa <<<"$1"; case "$2" in
  patch) pa=$((pa + 1)) ;; minor) mi=$((mi + 1)); pa=0 ;; major) ma=$((ma + 1)); mi=0; pa=0 ;;
  *) die "bad bump '$2'" ;; esac; echo "$ma.$mi.$pa"; }
kind=${BUMP:-$kind}
version=${VERSION:-$(bump "$latest" "$kind")}
git rev-parse -q --verify "v$version" >/dev/null && die "tag v$version already exists"

printf '\n%s → v%s (%s)\n\n%s\n\n' "v$latest" "$version" "$kind" "$notes"
read -rp "Build, tag and publish v$version? [y/N] " ok || true
[[ "$ok" == [yY] ]] || die "aborted"

build=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$PLIST")
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $version" "$PLIST"
/usr/libexec/PlistBuddy -c "Set CFBundleVersion $((build + 1))" "$PLIST"
make dmg || { git checkout -- "$PLIST"; die "build failed — version bump reverted"; }

{ printf '# Changelog\n\n## %s — %s\n\n%s\n' "$version" "$(date +%F)" "$notes"
  if [[ -f CHANGELOG.md ]]; then tail -n +2 CHANGELOG.md; fi; } >CHANGELOG.md.new
mv CHANGELOG.md.new CHANGELOG.md

git add CHANGELOG.md
git commit -q -m "Release $version" "$PLIST" CHANGELOG.md
git tag "v$version"
git push -q origin HEAD "v$version"
gh release create "v$version" "dist/Katalog-$version.dmg" --title "Katalog $version" --notes "$notes"
echo "Published v$version."

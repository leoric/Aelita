#!/bin/bash
# release.sh - Build, tag and publish a release: GitHub release plus Sparkle feed.
#
# Usage: Scripts/release.sh <version> [--yes] [--first-build=N]      e.g. Scripts/release.sh 2.1.3
#
# Sets the version (Constants.swift and the Xcode project) and commits it before tagging. The build number
# is the highest one in the feed plus the number of conventional commits since
# the last release tag (at least 1). The feed is the only source; if it has no
# builds yet, give the number with --first-build.
#
# The first run also creates the gh-pages branch and turns on GitHub Pages.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

REPO="leoric/Aelita"
FEED_URL="https://leoric.github.io/Aelita/appcast.xml"
export AELITA_APPCAST_DIR="${AELITA_APPCAST_DIR:-../aelita-releases}"
PAGES="$AELITA_APPCAST_DIR"
CONSTANTS="Utilities/Constants.swift"
PROJECT_FILE="Aelita.xcodeproj/project.xcproj"
CONVENTIONAL='^(feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)(\([^)]*\))?!?: '

die() { echo "❌ $1" >&2; exit 1; }
step() { echo; echo "▶ $1"; }

VERSION=""
YES=false
FIRST_BUILD=""
for arg in "$@"; do
    case "$arg" in
        --yes|-y) YES=true ;;
        --first-build=*) FIRST_BUILD="${arg#*=}" ;;
        -*) die "Unknown option: $arg" ;;
        *) VERSION="${arg#v}" ;;
    esac
done
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || die "Usage: $0 <major.minor.patch> [--yes] [--first-build=N]"
[[ -z "$FIRST_BUILD" || "$FIRST_BUILD" =~ ^[1-9][0-9]*$ ]] || die "--first-build needs a number"
TAG="v$VERSION"

# ---- Checks, before anything is changed ----
command -v gh >/dev/null 2>&1 || die "gh is missing: brew install gh"
gh auth status >/dev/null 2>&1 || die "Not logged in: gh auth login"
command -v create-dmg >/dev/null 2>&1 || die "create-dmg is missing: brew install create-dmg"

[ "$(git rev-parse --abbrev-ref HEAD)" = main ] || die "Switch to main first"
[ -z "$(git status --porcelain --untracked-files=no)" ] || die "Commit your changes first"
git fetch -q --tags origin
[ -z "$(git rev-list HEAD..origin/main)" ] || die "main is behind origin: git pull"
gh release view "$TAG" -R "$REPO" >/dev/null 2>&1 && die "Release $TAG already exists"
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    [ "$(git rev-list -n 1 "$TAG")" = "$(git rev-parse HEAD)" ] \
        || die "Tag $TAG exists on another commit"
fi

[ -f "$CONSTANTS" ] || die "$CONSTANTS not found"
grep -q '"MARKETING_VERSION\[config=Release\]"' "$PROJECT_FILE" || die "No Release version in $PROJECT_FILE"

# ---- gh-pages checkout that holds appcast.xml ----
# A checkout has .git at its top; a plain folder (from a manual --appcast) does not
if [ ! -e "$PAGES/.git" ]; then
    step "Setting up $PAGES"
    old=""
    if [ -e "$PAGES" ]; then
        old="$PAGES.bak-$(date +%s)"
        mv "$PAGES" "$old"
    fi
    git worktree prune
    if git rev-parse -q --verify refs/heads/gh-pages >/dev/null; then
        git worktree add "$PAGES" gh-pages
    elif git rev-parse -q --verify refs/remotes/origin/gh-pages >/dev/null; then
        git worktree add --track -b gh-pages "$PAGES" origin/gh-pages
    else
        git worktree add --detach "$PAGES"
        git -C "$PAGES" switch -q --orphan gh-pages
    fi
    if [ -n "$old" ] && [ -f "$old/appcast.xml" ] && [ ! -f "$PAGES/appcast.xml" ]; then
        cp "$old/appcast.xml" "$PAGES/"
    fi
fi
[ "$(git -C "$PAGES" symbolic-ref --short HEAD)" = gh-pages ] \
    || die "$PAGES is not on the gh-pages branch"

# Drop a feed edit left over from an aborted run
restore_feed() { git -C "$PAGES" checkout -q -- appcast.xml 2>/dev/null || true; }
restore_feed
if git ls-remote --exit-code --heads origin gh-pages >/dev/null 2>&1; then
    git -C "$PAGES" pull -q --ff-only origin gh-pages
fi

# ---- Build ----
CREATED_TAG=false
BUMP_COMMIT=""
PUBLISHING=false
SAVED_FEED=$(mktemp)
HAD_FEED=false
if [ -f "$PAGES/appcast.xml" ]; then
    cp "$PAGES/appcast.xml" "$SAVED_FEED"
    HAD_FEED=true
fi
cleanup() {
    # Nothing was published: leave no tag or feed entry behind
    if [ "$PUBLISHING" = false ]; then
        if [ "$HAD_FEED" = true ]; then
            cp "$SAVED_FEED" "$PAGES/appcast.xml"
        else
            rm -f "$PAGES/appcast.xml"
        fi
        if [ "$CREATED_TAG" = true ]; then git tag -d "$TAG" >/dev/null; fi
        # Undo the version bump, unless something was committed on top of it
        if [ -n "$BUMP_COMMIT" ] && [ "$(git rev-parse HEAD)" = "$BUMP_COMMIT" ]; then
            git reset -q HEAD~1
            git checkout -q -- "$CONSTANTS" "$PROJECT_FILE"
        fi
    fi
    rm -f "$SAVED_FEED"
}
trap cleanup EXIT

# ---- Version bump ----
read_constant() { sed -nE "s/.*static let $1 = \"([^\"]*)\".*/\1/p" "$CONSTANTS"; }

# Highest build in the feed; Sparkle writes it as an element or an attribute
published_build() {
    [ -f "$PAGES/appcast.xml" ] || { echo 0; return; }
    { echo 0; grep -oE 'sparkle:version(>|=")[0-9]+' "$PAGES/appcast.xml" \
        | grep -oE '[0-9]+$' || true; } | sort -n | tail -1
}

next_build() {
    local published count last_tag range major minor patch
    range=HEAD
    last_tag=""
    # Not this release's own tag, which a second run finds on HEAD
    if last_tag=$(git describe --tags --abbrev=0 --match 'v[0-9]*' --exclude "$TAG" 2>/dev/null); then
        range="$last_tag..HEAD"
    fi
    # Earlier bump commits are not counted; grep -c exits 1 on zero matches
    count=$(git log --format=%s "$range" | grep -v '^chore(release): ' \
        | grep -cE "$CONVENTIONAL" || true)
    published=$(published_build)
    if [ "$published" -gt 0 ]; then
        [ -z "$FIRST_BUILD" ] || die "The feed already has builds: drop --first-build"
        # Sparkle only offers a higher build
        BUILD=$((published + (count > 0 ? count : 1)))
    else
        [ -n "$FIRST_BUILD" ] || die "No build in $PAGES/appcast.xml. Restore the feed, or if nothing \
was ever published in it, add --first-build=N (higher than any build you have shipped)"
        BUILD=$FIRST_BUILD
    fi
    step "Version $VERSION, build $BUILD ($count commits since ${last_tag:-the start})"
}

bump_version() {
    local tmp
    [ -n "$(read_constant appVersion)" ] || die "No appVersion in $CONSTANTS"
    tmp=$(mktemp)
    sed -E "s/(static let appVersion = \")[^\"]*\"/\1$VERSION\"/" "$CONSTANTS" > "$tmp"
    cat "$tmp" > "$CONSTANTS"   # keeps the file's permissions
    # Builds made directly in Xcode take their version from the project
    sed -E "s/(\"MARKETING_VERSION\[config=Release\]\": \")[^\"]*\"/\1$VERSION\"/" "$PROJECT_FILE" > "$tmp"
    cat "$tmp" > "$PROJECT_FILE"
    rm -f "$tmp"

    git diff --quiet -- "$CONSTANTS" "$PROJECT_FILE" && return 0
    git commit -q -m "chore(release): $TAG" -- "$CONSTANTS" "$PROJECT_FILE"
    BUMP_COMMIT=$(git rev-parse HEAD)
}

next_build

# An existing tag or bump commit means an earlier run already did this
if ! git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    [ "$(git log -1 --format=%s)" = "chore(release): $TAG" ] || bump_version
    git tag "$TAG"
    CREATED_TAG=true
fi

step "Building $VERSION"
./Scripts/build-installer.sh --version "$VERSION" --build "$BUILD" --appcast
DMG="build/Aelita-$VERSION-AppleSilicon.dmg"
[ -f "$DMG" ] && [ -f "$DMG.sha256" ] || die "$DMG was not built"
grep -q "Aelita-$VERSION-AppleSilicon.dmg" "$PAGES/appcast.xml" \
    || die "The new DMG is not in appcast.xml"

# ---- Publish ----
if [ "$YES" = false ]; then
    echo
    echo "Test $DMG now if you like."
    read -r -p "Publish $TAG? [y/N] " answer
    [[ "$answer" == [yY] ]] || die "Not published"
fi
PUBLISHING=true

step "Creating the GitHub release"
git push -q origin main "$TAG"
gh release create "$TAG" "$DMG" "$DMG.sha256" -R "$REPO" \
    --verify-tag --title "Aelita $VERSION" --generate-notes

# Only after the upload, so the feed never points at a missing file
step "Publishing the appcast"
touch "$PAGES/.nojekyll"
git -C "$PAGES" add appcast.xml .nojekyll
git -C "$PAGES" commit -q -m "Appcast for $VERSION"
git -C "$PAGES" push -q -u origin gh-pages \
    || die "Release is up but the feed is not. Run: git -C $PAGES push -u origin gh-pages"

if ! gh api "repos/$REPO/pages" >/dev/null 2>&1; then
    gh api -X POST "repos/$REPO/pages" \
        -f 'source[branch]=gh-pages' -f 'source[path]=/' >/dev/null \
        || echo "⚠️  Turn Pages on by hand: Settings → Pages → gh-pages, / (root)"
fi

echo
echo "✅ Released $VERSION. The feed updates in a minute or two: $FEED_URL"

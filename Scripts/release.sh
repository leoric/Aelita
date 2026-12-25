#!/bin/bash
# release.sh - Build, tag and publish a release: GitHub release plus Sparkle feed.
#
# Usage: Scripts/release.sh <version> [--yes]      e.g. Scripts/release.sh 2.0.0
#
# The first run also creates the gh-pages branch and turns on GitHub Pages.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

REPO="leoric/Aelita"
FEED_URL="https://leoric.github.io/Aelita/appcast.xml"
export AELITA_APPCAST_DIR="${AELITA_APPCAST_DIR:-../aelita-releases}"
PAGES="$AELITA_APPCAST_DIR"

die() { echo "❌ $1" >&2; exit 1; }
step() { echo; echo "▶ $1"; }

VERSION=""
YES=false
for arg in "$@"; do
    case "$arg" in
        --yes|-y) YES=true ;;
        -*) die "Unknown option: $arg" ;;
        *) VERSION="${arg#v}" ;;
    esac
done
# build-installer.sh computes major*100 + minor*10 + patch, so larger parts collide
[[ "$VERSION" =~ ^[0-9]+\.[0-9]\.[0-9]$ ]] \
    || die "Usage: $0 <major.minor.patch> [--yes]  (minor and patch: 0-9)"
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
    fi
    rm -f "$SAVED_FEED"
}
trap cleanup EXIT

if ! git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    git tag "$TAG"
    CREATED_TAG=true
fi

step "Building $VERSION"
./Scripts/build-installer.sh --version "$VERSION" --appcast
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

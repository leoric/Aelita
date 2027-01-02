#!/bin/bash
# next-build.sh - Compute the next build number from appcast.xml and git history.
#
# Usage: Scripts/next-build.sh [--exclude-tag=<tag>] [--first-build=N] [--verbose|-v] [--porcelain] [--published]
#
# Prints the build number on stdout: the highest sparkle:version in appcast.xml
# plus the number of commits since the last v[0-9]* tag, excluding build and
# chore commits (at least 1). Uses AELITA_APPCAST_DIR (default: ../aelita-releases).
#
# Read-only: does not fetch tags or pull gh-pages, so run those first if needed.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

APPCAST_DIR="${AELITA_APPCAST_DIR:-../aelita-releases}"
APPCAST="$APPCAST_DIR/appcast.xml"
# Commit types that don't raise the build number
SKIPPED='^(build|chore)(\([^)]*\))?!?: '

die() { echo "❌ $1" >&2; exit 1; }

EXCLUDE_TAG=""
FIRST_BUILD=""
VERBOSE=false
PORCELAIN=false
PUBLISHED_ONLY=false
for arg in "$@"; do
    case "$arg" in
        --exclude-tag=*) EXCLUDE_TAG="${arg#*=}" ;;
        --first-build=*) FIRST_BUILD="${arg#*=}" ;;
        --verbose|-v) VERBOSE=true ;;
        --porcelain) PORCELAIN=true ;;
        --published) PUBLISHED_ONLY=true ;;
        -h|--help)
            sed -n '2,10p' Scripts/next-build.sh | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) die "Unknown option: $arg" ;;
    esac
done
[[ -z "$FIRST_BUILD" || "$FIRST_BUILD" =~ ^[1-9][0-9]*$ ]] \
    || die "--first-build needs a positive number"
[ "$VERBOSE" = false ] || [ "$PORCELAIN" = false ] \
    || die "Use either --verbose or --porcelain, not both"

# Highest build in the feed; Sparkle writes it as an element or an attribute
published_build() {
    [ -f "$APPCAST" ] || { echo 0; return; }
    { echo 0; grep -oE 'sparkle:version(>|=")[0-9]+' "$APPCAST" \
        | grep -oE '[0-9]+$' || true; } | sort -n | tail -1
}

# Only the highest build in the feed (0 if none), for build-installer.sh
if [ "$PUBLISHED_ONLY" = true ]; then
    published_build
    exit 0
fi

describe_args=(--tags --abbrev=0 --match 'v[0-9]*')
[ -z "$EXCLUDE_TAG" ] || describe_args+=(--exclude "$EXCLUDE_TAG")

range=HEAD
last_tag=""
if last_tag=$(git describe "${describe_args[@]}" 2>/dev/null); then
    range="$last_tag..HEAD"
fi

# grep -c exits 1 when the count is zero
count=$(git log --format=%s "$range" | grep -cvE "$SKIPPED" || true)
published=$(published_build)

if [ "$published" -gt 0 ]; then
    [ -z "$FIRST_BUILD" ] || die "The feed already has builds: drop --first-build"
    # Sparkle only offers a higher build
    build=$((published + (count > 0 ? count : 1)))
    reason="feed max: $published"
    [ "$count" -gt 0 ] || reason="$reason, floor: +1"
else
    [ -n "$FIRST_BUILD" ] || die "No build in $APPCAST. Restore the feed, or if nothing \
was ever published in it, add --first-build=N (higher than any build you have shipped)"
    build=$FIRST_BUILD
    reason="feed empty, using --first-build"
fi

if [ "$PORCELAIN" = true ]; then
    printf '%s %s %s\n' "$build" "$count" "$last_tag"
else
    if [ "$VERBOSE" = true ]; then
        echo "$count commits since ${last_tag:-the start} ($reason)" >&2
    fi
    echo "$build"
fi

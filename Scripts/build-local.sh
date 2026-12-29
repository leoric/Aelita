#!/usr/bin/env bash
set -euo pipefail

# Run from the repository root regardless of where the script is invoked
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source Scripts/adhoc-resign.sh

# Like build-installer.sh, keep xcodebuild to itself unless asked: -quiet leaves
# only warnings and errors.
XCODEBUILD_FLAGS=(-quiet)

INSTALL=false
for arg in "$@"; do
  case "$arg" in
    --install)
      INSTALL=true
      ;;
    -v|--verbose)
      XCODEBUILD_FLAGS=()
      ;;
    *)
      echo "Unknown option: $arg" >&2
      echo "Usage: $0 [--install] [-v|--verbose]" >&2
      exit 1
      ;;
  esac
done

DERIVED_DATA=build/DerivedData
ARCHIVE=build/local/Aelita.xcarchive
BUILT_APP=build/local/Aelita.app

rm -rf build/local
mkdir -p build/local

# Archive, as build-installer.sh does for releases. A plain `xcodebuild build`
# leaves the symbols in the binary, which makes the app much larger.
xcodebuild archive \
  ${XCODEBUILD_FLAGS[@]+"${XCODEBUILD_FLAGS[@]}"} \
  -project Aelita.xcodeproj \
  -scheme Aelita \
  -configuration Release \
  -archivePath "$ARCHIVE" \
  -derivedDataPath "$DERIVED_DATA" \
  -destination "platform=macOS" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=YES \
  CODE_SIGNING_ALLOWED=YES \
  CODE_SIGN_STYLE=Manual \
  ENABLE_HARDENED_RUNTIME=NO \
  OTHER_CODE_SIGN_FLAGS="" \
  DEVELOPMENT_TEAM=""

ditto "$ARCHIVE/Products/Applications/Aelita.app" "$BUILT_APP"

# Re-sign ad-hoc, like an ad-hoc release
adhoc_resign "$BUILT_APP"

if [[ "$INSTALL" == true ]]; then
  APP=/Applications/Aelita.app
  if [[ -e "$APP" ]]; then
    # Name the backup after the commit the installed app was built from.
    OLD_HASH=$(/usr/libexec/PlistBuddy -c "Print :GitCommitHash" "$APP/Contents/Info.plist" 2>/dev/null) || OLD_HASH=""
    NAME="/Applications/Aelita ${OLD_HASH:-Old}"
    BACKUP="$NAME.app"
    # Never overwrite an earlier backup: number this one instead. (mv would
    # otherwise put the app inside the existing bundle.)
    N=2
    while [[ -e "$BACKUP" ]]; do
      BACKUP="$NAME $N.app"
      N=$((N + 1))
    done
    mv "$APP" "$BACKUP"
    echo "Kept the previous build as $BACKUP"
  fi
  mv "$BUILT_APP" /Applications/
  echo "Installed Aelita.app to /Applications/"
fi

#!/usr/bin/env bash
set -euo pipefail

# Run from the repository root regardless of where the script is invoked
cd "$(dirname "${BASH_SOURCE[0]}")/.."

INSTALL=false
for arg in "$@"; do
  case "$arg" in
    --install)
      INSTALL=true
      ;;
    *)
      echo "Unknown option: $arg" >&2
      echo "Usage: $0 [--install]" >&2
      exit 1
      ;;
  esac
done

xcodebuild build \
  -project Aelita.xcodeproj \
  -scheme Aelita \
  -configuration Release \
  -derivedDataPath build/DerivedData \
  -destination "platform=macOS,arch=arm64" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=YES \
  DEVELOPMENT_TEAM=""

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
  mv build/DerivedData/Build/Products/Release/Aelita.app /Applications/
  echo "Installed Aelita.app to /Applications/"
fi

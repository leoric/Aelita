#!/bin/bash

# build-installer.sh - Build and create a DMG installer for Aelita
#
# Signing modes:
#   * Default (no AELITA_DEVELOPER_ID / AELITA_TEAM_ID set, or --adhoc):
#     ad-hoc signed, not notarized. No Apple account needed.
#   * Developer ID (both env vars set): signed with your Developer ID and,
#     unless --bypass-notary is given, notarized.

set -e  # Exit on error

# Configuration
APP_NAME="Aelita"
SCHEME="Aelita"
CONFIGURATION="Release"
PROJECT="Aelita.xcodeproj"
NOTARY_PROFILE="Aelita"

# Appcast (--appcast). APPCAST_DIR keeps appcast.xml between releases; it must be
# outside build/, which is cleared on every run.
REPO_URL="https://github.com/leoric/Aelita"
APPCAST_DIR="${AELITA_APPCAST_DIR:-../aelita-releases}"
DERIVED_DATA="build/DerivedData"  # kept between runs
SPARKLE_BIN="${SPARKLE_BIN:-$DERIVED_DATA/SourcePackages/artifacts/sparkle/Sparkle/bin}"

# Dev distribution (--dev); must match the project's Dev configuration
DEV_CONFIGURATION="Dev"
DEV_BUNDLE_ID="org.Aelita.debug"
DEV_APP_NAME="Aelita Dev"

# DMG window appearance. Sizes are in points; the background is rendered at 1x
# and 2x. DMG_BG_BLUR is a percentage of a 30 pt Gaussian blur.
DMG_BG_IMAGE=".github/assets/hero_screenshot.png"
DMG_BG_BLUR=15
DMG_WINDOW_W=600
DMG_WINDOW_H=600
DMG_ICON_SIZE=128
DMG_ICON_Y=260
DMG_APP_X=150
DMG_LINK_X=450

# Read from environment variables
TEAM_ID="${AELITA_TEAM_ID:-}"
DEVELOPER_ID="${AELITA_DEVELOPER_ID:-}"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Logging functions
log() { echo -e "✅ $1"; }
error() { echo -e "❌ $1" >&2; }
warning() { echo -e "⚠️  $1"; }
info() { echo -e "ℹ️  $1"; }

# Check required tools
check_requirements() {
    local missing_tools=()

    # Check for Xcode
    if ! command -v xcodebuild >/dev/null 2>&1; then
        missing_tools+=("xcodebuild (Install Xcode from App Store)")
    fi

    # Check for git
    if ! command -v git >/dev/null 2>&1; then
        missing_tools+=("git (Install Xcode Command Line Tools)")
    fi

    # Check for codesign
    if ! command -v codesign >/dev/null 2>&1; then
        missing_tools+=("codesign (Install Xcode Command Line Tools)")
    fi

    # Check for notarytool (if not bypassing)
    if [ "$BYPASS_NOTARY" = false ] && ! command -v xcrun >/dev/null 2>&1; then
        missing_tools+=("xcrun (Install Xcode Command Line Tools)")
    fi

    # Check optional tools
    if ! command -v xcpretty >/dev/null 2>&1; then
        warning "xcpretty not found - install with: gem install xcpretty"
        warning "Build output will be verbose without xcpretty"
    fi

    if ! command -v create-dmg >/dev/null 2>&1; then
        warning "create-dmg not found - install with: brew install create-dmg"
        warning "Using fallback DMG creation method"
    fi

    # Exit if required tools are missing
    if [ ${#missing_tools[@]} -gt 0 ]; then
        error "Missing required tools:"
        for tool in "${missing_tools[@]}"; do
            error "  - $tool"
        done
        echo ""
        error "Please install the missing tools and try again."
        exit 1
    fi

    # Auto-detect project directory
    if [ -e "$PROJECT" ]; then
        # Already in project root (-e checks if exists, whether file or directory)
        PROJECT_ROOT="."
    elif [ -e "../$PROJECT" ]; then
        # In Scripts directory
        PROJECT_ROOT=".."
        cd "$PROJECT_ROOT"
        log "Changed to project root directory"
    else
        error "Cannot find $PROJECT"
        error "Please run this script from the project root or Scripts directory"
        exit 1
    fi
}

# Fail early if any key declared in Secrets.xcconfig.template is missing or blank
# in Secrets.xcconfig (an unset build setting becomes an empty Info.plist string,
# silently disabling the integration). Value correctness isn't checked.
check_secrets() {
    local template="Configuration/Secrets.xcconfig.template"
    local secrets="Configuration/Secrets.xcconfig"

    if [ ! -f "$template" ]; then
        warning "No $template found - skipping secrets validation"
        return 0
    fi
    if [ ! -f "$secrets" ]; then
        error "$secrets is missing! Copy it from the template and fill it in:"
        error "  cp $template $secrets"
        exit 1
    fi

    # Record keys with a non-empty value in secrets, then print any template key
    # that wasn't recorded. `//` comment lines don't match /^[A-Za-z_]/; values
    # may contain `=` (rejoined), so the escaped report URL survives.
    local missing
    missing=$(awk -F= '
        function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
        trim($1) !~ /^[A-Za-z_]/ { next }
        FNR == NR { v = $2; for (i = 3; i <= NF; i++) v = v "=" $i
                    if (trim(v) != "") seen[trim($1)] = 1; next }
        !(trim($1) in seen) { print "  - " trim($1) }
    ' "$secrets" "$template")

    if [ -n "$missing" ] && [ "$ADHOC" = true ]; then
        warning "Blank in $secrets (the matching features will be disabled):"
        echo "$missing"
    elif [ -n "$missing" ]; then
        error "Secrets missing or blank in $secrets (declared in $template):"
        echo "$missing" >&2
        error "An unset build setting becomes an empty Info.plist string and"
        error "silently disables the integration. Fill these in before building."
        exit 1
    fi

    log "Secrets validated ($secrets)"
}

# Progress animation
show_progress() {
    local pid=$1
    tput civis  # Hide cursor
    while kill -0 $pid 2>/dev/null; do
        for dots in "" "." ".." "..."; do
            printf "\r   Building%-4s " "$dots"
            sleep 0.1
            kill -0 $pid 2>/dev/null || break
        done
    done
    printf "\r                    \r"
    tput cnorm  # Show cursor
}

# Run xcodebuild with standard parameters
run_build() {
    local action="$1"
    local log_file="$2"
    local arch="$3"
    shift 3

    # Configure signing: Developer ID if configured, otherwise ad-hoc
    local sign_config=""
    if [ -n "$DEVELOPER_ID" ] && [ "$DEVELOPER_ID" != "-" ]; then
        # Use Developer ID (paid account)
        sign_config="DEVELOPMENT_TEAM='$TEAM_ID' CODE_SIGN_IDENTITY='$DEVELOPER_ID' CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Manual ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS='--timestamp --options=runtime'"
    else
        # Ad-hoc signing: no Apple account, no hardened runtime (library validation
        # would reject the embedded frameworks, which carry no shared Team ID)
        sign_config="DEVELOPMENT_TEAM='' CODE_SIGN_IDENTITY='-' CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Manual ENABLE_HARDENED_RUNTIME=NO OTHER_CODE_SIGN_FLAGS=''"
    fi

    local cmd="xcodebuild $action \
        -project '$PROJECT' \
        -scheme '$SCHEME' \
        -configuration '$CONFIGURATION' \
        $sign_config \
        MARKETING_VERSION='$VERSION' \
        CURRENT_PROJECT_VERSION='$VERSION' \
        ARCHS='$arch' \
        ONLY_ACTIVE_ARCH=NO \
        $*"

    if [ "$VERBOSE" = false ]; then
        cmd="$cmd -quiet"
        if command -v xcpretty >/dev/null 2>&1; then
            (eval "$cmd" 2>&1 | tee "$log_file" | xcpretty --no-utf --simple >/dev/null 2>&1) &
            local pid=$!
            show_progress $pid
            wait $pid
            return $?
        fi
    fi

    eval "$cmd" 2>&1 | tee "$log_file"
    return ${PIPESTATUS[0]}
}

# Notarize function (app or dmg)
notarize() {
    local file="$1"
    local type="$2"

    info "Notarizing $type (this may take 5-15 minutes)..."

    # Create zip if it's an app
    if [[ "$file" == *.app ]]; then
        local zip_path="${file}.zip"
        ditto -c -k --keepParent "$file" "$zip_path"
        file="$zip_path"
    fi

    # Submit for notarization
    if xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait; then
        log "$type notarization completed"

        # Staple the ticket (use original path for .app)
        local staple_target="${1}"
        xcrun stapler staple "$staple_target"

        # Clean up zip if created
        [[ "$file" == *.zip ]] && rm -f "$file"
        return 0
    else
        error "$type notarization failed!"
        [[ "$file" == *.zip ]] && rm -f "$file"
        return 1
    fi
}

# Re-sign every nested component ad-hoc, inside-out, then the app itself, keeping
# the entitlements Xcode embedded. Sparkle's XPC services only load from a
# consistently signed bundle, so this also verifies the result.
adhoc_resign() {
    local app="$1"
    local fw_dir="$app/Contents/Frameworks"
    local sparkle="$fw_dir/Sparkle.framework"

    if [ -d "$sparkle" ]; then
        local ver="$sparkle/Versions/B"
        [ -d "$ver" ] || ver="$sparkle/Versions/Current"
        local item
        for item in "$ver"/XPCServices/*.xpc "$ver/Updater.app" "$ver/Autoupdate"; do
            if [ -e "$item" ]; then
                codesign --force --sign - --preserve-metadata=entitlements "$item" || return 1
            fi
        done
        codesign --force --sign - "$sparkle" || return 1
    fi

    local fw
    for fw in "$fw_dir"/*.framework; do
        if [ -d "$fw" ] && [ "$fw" != "$sparkle" ]; then
            codesign --force --sign - "$fw" || return 1
        fi
    done

    codesign --force --sign - --preserve-metadata=entitlements,identifier "$app" || return 1
    codesign --verify --deep --strict "$app" || return 1
}

# Render the DMG window background (blurred screenshot, glass panel, arrow and
# instructions) as a HiDPI TIFF. Uses the Swift toolchain that ships with Xcode.
make_dmg_background() {
    local out="$1"
    local app_name="$2"
    local work
    work="$(dirname "$out")"

    if [ ! -f "$DMG_BG_IMAGE" ]; then
        warning "$DMG_BG_IMAGE not found"
        return 1
    fi

    cat > "$work/background.swift" <<'SWIFT'
import AppKit
import CoreImage
import ImageIO

let args = CommandLine.arguments
let source = args[1], outDir = args[2], appName = args[3]
let blurPercent = Double(args[4])!
let width = CGFloat(Double(args[5])!), height = CGFloat(Double(args[6])!)
let iconY = CGFloat(Double(args[7])!)
let appX = CGFloat(Double(args[8])!), linkX = CGFloat(Double(args[9])!)

guard let input = CGImageSourceCreateWithURL(URL(fileURLWithPath: source) as CFURL, nil),
      let photo = CGImageSourceCreateImageAtIndex(input, 0, nil) else {
    fatalError("Cannot read \(source)")
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ciContext = CIContext()

// Layout is measured from the top, like Finder; CoreGraphics measures from the bottom
func rect(_ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
    CGRect(x: x, y: height - top - h, width: w, height: h)
}
func point(_ x: CGFloat, _ top: CGFloat) -> CGPoint { CGPoint(x: x, y: height - top) }
func white(_ alpha: CGFloat) -> CGColor { CGColor(srgbRed: 1, green: 1, blue: 1, alpha: alpha) }
func black(_ alpha: CGFloat) -> CGColor { CGColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha) }

func makeContext(_ scale: CGFloat) -> CGContext {
    CGContext(data: nil, width: Int(width * scale), height: Int(height * scale),
              bitsPerComponent: 8, bytesPerRow: 0, space: space,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func blurred(_ image: CGImage, radius: Double) -> CGImage {
    let ci = CIImage(cgImage: image)
    let result = ci.clampedToExtent()
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
        .cropped(to: ci.extent)
    return ciContext.createCGImage(result, from: ci.extent)!
}

func drawText(_ text: String, size: CGFloat, weight: NSFont.Weight, alpha: CGFloat, centerY: CGFloat) {
    let string = NSAttributedString(string: text, attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: NSColor(white: 1, alpha: alpha),
    ])
    let bounds = string.size()
    string.draw(at: CGPoint(x: (width - bounds.width) / 2, y: height - centerY - bounds.height / 2))
}

func render(_ scale: CGFloat, to name: String) {
    let full = CGRect(x: 0, y: 0, width: width, height: height)

    // Screenshot: fill the window, centered horizontally, aligned to the top
    let base = makeContext(scale)
    base.scaleBy(x: scale, y: scale)
    base.setFillColor(white(1))
    base.fill(full)
    base.interpolationQuality = .high
    let fill = max(width / CGFloat(photo.width), height / CGFloat(photo.height))
    let w = CGFloat(photo.width) * fill, h = CGFloat(photo.height) * fill
    base.draw(photo, in: rect((width - w) / 2, 0, w, h))
    let sharp = base.makeImage()!

    let radius = blurPercent / 100 * 30 * Double(scale)
    let context = makeContext(scale)
    context.scaleBy(x: scale, y: scale)
    context.draw(blurred(sharp, radius: radius), in: full)

    // Darken the lower part so the white instructions stay readable
    let shade = CGGradient(colorsSpace: space,
                           colors: [black(0), black(0.7), black(0.8)] as CFArray,
                           locations: [0, 0.35, 1])!
    context.drawLinearGradient(shade, start: point(0, 385), end: point(0, height),
                               options: [.drawsAfterEndLocation])

    // Frosted panel. Finder draws black icon labels, so it has to stay light.
    let panel = rect(40, iconY - 80, width - 80, 200)
    let shape = CGPath(roundedRect: panel, cornerWidth: 36, cornerHeight: 36, transform: nil)

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -8 * scale), blur: 24 * scale, color: black(0.3))
    context.addPath(shape)
    context.setFillColor(white(1))
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(shape)
    context.clip()
    context.draw(blurred(sharp, radius: radius * 6), in: full)
    context.setFillColor(white(0.55))
    context.fill(panel)
    context.restoreGState()

    context.addPath(shape)
    context.setStrokeColor(white(0.7))
    context.setLineWidth(1)
    context.strokePath()

    // Arrow from the app to Applications, with a soft shadow to lift it
    let mid = (appX + linkX) / 2, arrowY = iconY + 16
    context.saveGState()
    context.setShadow(offset: .zero, blur: 4 * scale, color: black(0.35))
    context.setStrokeColor(white(0.95))
    context.setLineWidth(4)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.move(to: point(mid - 40, arrowY))
    context.addLine(to: point(mid + 40, arrowY))
    context.move(to: point(mid + 18, arrowY - 13))
    context.addLine(to: point(mid + 40, arrowY))
    context.addLine(to: point(mid + 18, arrowY + 13))
    context.strokePath()
    context.restoreGState()

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    drawText("To install \(appName),", size: 20, weight: .bold, alpha: 1, centerY: 448)
    drawText("drag the icon into the Applications folder", size: 13, weight: .regular,
             alpha: 0.7, centerY: 476)
    NSGraphicsContext.restoreGraphicsState()

    let url = URL(fileURLWithPath: outDir).appendingPathComponent(name)
    let output = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    let dpi = 72 * Double(scale)
    CGImageDestinationAddImage(output, context.makeImage()!, [
        kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi,
    ] as CFDictionary)
    guard CGImageDestinationFinalize(output) else { fatalError("Cannot write \(name)") }
}

render(1, to: "background.png")
render(2, to: "background@2x.png")
SWIFT

    xcrun swift "$work/background.swift" "$DMG_BG_IMAGE" "$work" "$app_name" \
        "$DMG_BG_BLUR" "$DMG_WINDOW_W" "$DMG_WINDOW_H" "$DMG_ICON_Y" \
        "$DMG_APP_X" "$DMG_LINK_X" || return 1
    tiffutil -cathidpicheck "$work/background.png" "$work/background@2x.png" \
        -out "$out" >/dev/null || return 1
}

# Create DMG for specific architecture
create_installer() {
    local arch="$1"
    local suffix="$2"
    local display_name="$3"

    log "Building $display_name version..."

    local archive_path="$BUILD_DIR/$DMG_NAME-$suffix.xcarchive"
    local export_path="$BUILD_DIR/export-$suffix"
    local dmg_path="$BUILD_DIR/${DMG_NAME}-${DMG_VERSION}-$suffix.dmg"
    local error_log="$BUILD_DIR/build-$suffix.log"

    # Step 1: Archive
    info "Archiving for $display_name..."
    run_build archive "$error_log" "$arch" \
        -archivePath "$archive_path" \
        -derivedDataPath "$DERIVED_DATA" \
        -destination "platform=macOS" \
        MARKETING_VERSION="$VERSION" \
        CURRENT_PROJECT_VERSION="$BUILD_NUMBER"

    if [ ! -d "$archive_path" ]; then
        error "Archive failed for $display_name! Check $error_log for details"
        grep -E "(error:|ERROR:|failed|FAILED)" "$error_log" 2>/dev/null | tail -10
        return 1
    fi

    # Step 2: Export based on signing method
    info "Exporting app..."
    mkdir -p "$export_path"

    if [ -n "$DEVELOPER_ID" ] && [ "$DEVELOPER_ID" != "-" ]; then
        # Export with Developer ID
        cat > "$BUILD_DIR/exportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>teamID</key>
    <string>$TEAM_ID</string>
</dict>
</plist>
EOF

        xcodebuild -exportArchive \
            -archivePath "$archive_path" \
            -exportPath "$export_path" \
            -exportOptionsPlist "$BUILD_DIR/exportOptions.plist" &>/dev/null
    else
        # Ad-hoc: no export profile needed, take the app straight from the archive
        cp -R "$archive_path/Products/Applications/$APP_BUNDLE_NAME.app" "$export_path/" \
            && adhoc_resign "$export_path/$APP_BUNDLE_NAME.app" \
            || { error "Ad-hoc signing failed"; return 1; }
    fi

    [ -d "$export_path/$APP_BUNDLE_NAME.app" ] || { error "Export failed"; return 1; }

    # Step 3: Notarize app (skip if bypassing)
    if [ "$BYPASS_NOTARY" = false ]; then
        notarize "$export_path/$APP_BUNDLE_NAME.app" "app" || return 1
    else
        warning "Skipping app notarization (signed but not notarized)"
    fi

    # Step 4: Create DMG
    info "Creating DMG for $display_name..."
    # Both methods package a folder that holds only the app
    local dmg_dir="$BUILD_DIR/dmg-$suffix"
    mkdir -p "$dmg_dir"
    cp -R "$export_path/$APP_BUNDLE_NAME.app" "$dmg_dir/"

    if command -v create-dmg >/dev/null 2>&1; then
        # A failed background only costs the looks, not the build
        local bg_dir="$BUILD_DIR/dmg-background-$suffix"
        local bg_args=()
        mkdir -p "$bg_dir"
        if make_dmg_background "$bg_dir/background.tiff" "$APP_BUNDLE_NAME"; then
            bg_args=(--background "$bg_dir/background.tiff")
        else
            warning "Could not render the DMG background - using a plain window"
        fi

        # Homebrew's create-dmg: options, then output DMG, then source folder
        create-dmg \
            --volname "$APP_BUNDLE_NAME $DMG_VERSION" \
            "${bg_args[@]}" \
            --window-pos 200 120 \
            --window-size "$DMG_WINDOW_W" "$DMG_WINDOW_H" \
            --icon-size "$DMG_ICON_SIZE" \
            --text-size 16 \
            --icon "$APP_BUNDLE_NAME.app" "$DMG_APP_X" "$DMG_ICON_Y" \
            --hide-extension "$APP_BUNDLE_NAME.app" \
            --app-drop-link "$DMG_LINK_X" "$DMG_ICON_Y" \
            "$dmg_path" "$dmg_dir" || { error "create-dmg failed"; return 1; }
        rm -rf "$bg_dir"
    else
        # Fallback to hdiutil
        ln -s /Applications "$dmg_dir/Applications"
        hdiutil create -volname "$APP_BUNDLE_NAME $DMG_VERSION" \
            -srcfolder "$dmg_dir" -ov -format UDZO "$dmg_path"
    fi
    rm -rf "$dmg_dir"

    [ -f "$dmg_path" ] || { error "DMG creation failed!"; return 1; }

    # Step 5: Sign DMG if we have Developer ID
    if [ -n "$DEVELOPER_ID" ] && [ "$DEVELOPER_ID" != "-" ]; then
        info "Signing DMG..."
        codesign --force --sign "$DEVELOPER_ID" "$dmg_path"

        if [ "$BYPASS_NOTARY" = false ]; then
            notarize "$dmg_path" "DMG" || return 1
        else
            warning "Skipping DMG notarization (signed but not notarized)"
        fi
    else
        info "DMG left unsigned (ad-hoc build)"
    fi

    # Generate checksum
    cd "$BUILD_DIR" && shasum -a 256 "$(basename "$dmg_path")" > "$(basename "$dmg_path").sha256" && cd - >/dev/null

    # Cleanup
    rm -rf "$archive_path" "$export_path" "$error_log" "$BUILD_DIR/exportOptions.plist"

    log "$display_name installer created: $dmg_path"
    return 0
}

# Everything --appcast needs, checked before the long build
check_appcast() {
    if [ "$DEV_BUILD" = true ] || [[ "$VERSION" == dev* ]]; then
        error "--appcast needs a release version: tag HEAD or pass --version, and drop --dev"
        exit 1
    fi

    if [ ! -x "$SPARKLE_BIN/generate_appcast" ]; then
        info "Fetching packages for Sparkle's tools..."
        xcodebuild -resolvePackageDependencies -project "$PROJECT" -scheme "$SCHEME" \
            -derivedDataPath "$DERIVED_DATA" >/dev/null || true
    fi
    if [ ! -x "$SPARKLE_BIN/generate_appcast" ] || [ ! -x "$SPARKLE_BIN/generate_keys" ]; then
        error "Sparkle tools not found in $SPARKLE_BIN"
        exit 1
    fi

    # A feed signed with any other key is rejected by installed copies
    local app_key keychain_key
    app_key=$(sed -n '/<key>SUPublicEDKey<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' Configuration/Info.plist)
    keychain_key=$("$SPARKLE_BIN/generate_keys" -p 2>/dev/null) || keychain_key=""
    if [ -z "$app_key" ] || [ "$app_key" != "$keychain_key" ]; then
        error "SUPublicEDKey in Configuration/Info.plist does not match the key in your Keychain"
        error "Compare it with: $SPARKLE_BIN/generate_keys -p"
        exit 1
    fi

    log "Appcast checks passed"
}

# Add the new DMG to appcast.xml. Only the existing feed and this DMG are staged,
# so the download prefix of this release is not applied to older ones.
make_appcast() {
    local dmg="$BUILD_DIR/${DMG_NAME}-${DMG_VERSION}-AppleSilicon.dmg"
    local feed="$APPCAST_DIR/appcast.xml"
    local staging
    staging=$(mktemp -d)

    mkdir -p "$APPCAST_DIR"
    if [ -f "$feed" ]; then
        cp "$feed" "$staging/"
    else
        warning "No $feed yet - starting a new feed"
    fi
    cp "$dmg" "$staging/"

    "$SPARKLE_BIN/generate_appcast" \
        --download-url-prefix "$REPO_URL/releases/download/v$VERSION/" \
        "$staging" || { error "generate_appcast failed"; rm -rf "$staging"; return 1; }

    cp "$staging/appcast.xml" "$feed"
    rm -rf "$staging"

    log "Appcast written to $feed"
    info "Upload the DMG and .sha256 to release v$VERSION, then publish appcast.xml to GitHub Pages"
}

# Print usage
print_usage() {
    echo "Usage: $0 [options]"
    echo "Options:"
    echo "  --version <version>  Specify version number (e.g., 1.0.0)"
    echo "  --verbose           Show full build output"
    echo "  --adhoc             Ad-hoc sign, no notarization (default without a Developer ID)"
    echo "  --bypass-notary     Skip notarization (still signs with Developer ID)"
    echo "  --dev               Build a dev installer ($DEV_BUNDLE_ID, separate library)"
    echo "  --appcast           Also write the Sparkle appcast.xml (needs a release version)"
    echo "  --help              Show this help message"
}

# Print bypass instructions
print_bypass_instructions() {
    if [ -n "$DEVELOPER_ID" ] && [ "$DEVELOPER_ID" != "-" ]; then
        # Instructions for Developer ID signed but not notarized
        echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        echo -e "${YELLOW}⚠️  Signed but Not Notarized - Testing Build${NC}"
        echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}\n"

        echo -e "This build is signed with your Developer ID but not notarized."
        echo -e "Users will see an 'unidentified developer' warning.\n"

        echo -e "${GREEN}To install:${NC}"
        echo -e "  1. Right-click the DMG → Open"
        echo -e "  2. Click 'Open' in the warning dialog"
        echo -e "  3. Drag Aelita to Applications"
        echo -e "  4. Right-click Aelita.app → Open"
        echo -e "  5. Click 'Open' in the warning dialog\n"
    else
        # Instructions for ad-hoc signed builds
        echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        echo -e "${YELLOW}⚠️  Ad-hoc signed, not notarized${NC}"
        echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}\n"

        echo -e "macOS blocks the first launch of a downloaded copy."
        echo -e "${GREEN}To install:${NC}"
        echo -e "  1. Open the DMG and drag Aelita to Applications"
        echo -e "  2. Open Aelita; when macOS blocks it, go to System Settings → Privacy & Security"
        echo -e "  3. Click 'Open Anyway'"
        echo -e "  Or, in Terminal: xattr -dr com.apple.quarantine /Applications/$APP_BUNDLE_NAME.app\n"
        return
    fi

    echo -e "${YELLOW}Note:${NC} This build is for testing only, not for distribution to end users.\n"
}

# Parse arguments
VERSION=""
VERBOSE=false
BYPASS_NOTARY=false
DEV_BUILD=false
ADHOC=false
APPCAST=false

while [[ $# -gt 0 ]]; do
    case $1 in
        --version) VERSION="$2"; shift 2 ;;
        --dev) DEV_BUILD=true; shift ;;
        --appcast) APPCAST=true; shift ;;
        --verbose) VERBOSE=true; shift ;;
        --universal|--intel-only|--arm-only|--separate)
            error "$1 is no longer supported: Aelita ships for Apple Silicon only"; exit 1 ;;
        --adhoc) ADHOC=true; shift ;;
        --bypass-notary) BYPASS_NOTARY=true; shift ;;
        --help) print_usage; exit 0 ;;
        *) error "Unknown option: $1"; exit 1 ;;
    esac
done

# APP_BUNDLE_NAME is the .app on disk; DMG_NAME is the file-safe output prefix
if [ "$DEV_BUILD" = true ]; then
    CONFIGURATION="$DEV_CONFIGURATION"
    APP_BUNDLE_NAME="$DEV_APP_NAME"
    DMG_NAME="Aelita-Dev"
else
    APP_BUNDLE_NAME="$APP_NAME"
    DMG_NAME="$APP_NAME"
fi

# Without a Developer ID (or with --adhoc) build ad-hoc signed and skip notarization
if [ "$ADHOC" = true ] || [ -z "$TEAM_ID" ] || [ -z "$DEVELOPER_ID" ]; then
    ADHOC=true
    BYPASS_NOTARY=true
    TEAM_ID=""
    DEVELOPER_ID=""
    info "No Developer ID in use - building ad-hoc signed (not notarized)"
elif [ "$BYPASS_NOTARY" = true ]; then
    info "Using Developer ID for signing (without notarization)"
fi

# Check for notarization credentials (skip if bypassing)
if [ "$BYPASS_NOTARY" = false ]; then
    if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" &>/dev/null; then
        error "Notarization credentials not found!"
        error "Please run: xcrun notarytool store-credentials '$NOTARY_PROFILE'"
        error "  --apple-id 'your-apple-id@email.com'"
        error "  --team-id '$TEAM_ID'"
        error "  --password 'your-app-specific-password'"
        exit 1
    fi
elif [ "$ADHOC" = false ]; then
    warning "Bypassing notarization - app will be signed but not notarized"
fi

# Check requirements
check_requirements

# Validate Secrets.xcconfig against the template (cwd is now the project root)
check_secrets

# Detect version if not specified
if [ -z "$VERSION" ]; then
    # Get the last tag
    LAST_TAG=$(git describe --tags --abbrev=0 2>/dev/null || echo "")

    if [ -n "$LAST_TAG" ]; then
        # Check if HEAD is at the tag
        TAG_COMMIT=$(git rev-list -n 1 "$LAST_TAG" 2>/dev/null)
        HEAD_COMMIT=$(git rev-parse HEAD 2>/dev/null)

        if [ "$TAG_COMMIT" = "$HEAD_COMMIT" ]; then
            # No commits since tag, use tag version
            VERSION="${LAST_TAG#v}"  # Remove 'v' prefix if present
            log "At tag $LAST_TAG, using version: $VERSION"
        else
            # Commits exist after tag, use dev version
            SHORT_SHA=$(git rev-parse --short=8 HEAD)
            VERSION="dev-${SHORT_SHA}"
            log "Commits found after $LAST_TAG, using development version: $VERSION"
        fi
    else
        # No tags found, use dev version
        SHORT_SHA=$(git rev-parse --short=8 HEAD 2>/dev/null || echo "unknown")
        VERSION="dev-${SHORT_SHA}"
        log "No tags found, using development version: $VERSION"
    fi
fi

# Version used in output names only; "Aelita-Dev" already says dev, so drop "dev-"
DMG_VERSION="$VERSION"
[ "$DEV_BUILD" = true ] && DMG_VERSION="${DMG_VERSION#dev-}"

[ "$APPCAST" = true ] && check_appcast

# Calculate production build number from version string
get_production_build_number() {
    local version="$1"
    # Remove any 'v' prefix and extract numbers
    local clean_version="${version#v}"
    IFS='.' read -r major minor patch <<< "$clean_version"
    # Default to 0 if patch is empty
    patch=${patch:-0}
    echo "$((major * 100 + minor * 10 + patch))"
}

# Determine build number from version
if [[ "$VERSION" == *"beta"* ]]; then
    # For beta versions, use build number 1-99
    # Extract beta number if present (e.g., 1.0.0-beta-4 becomes 4)
    if [[ "$VERSION" =~ beta-([0-9]+) ]]; then
        BUILD_NUMBER="${BASH_REMATCH[1]}"
    else
        BUILD_NUMBER="1"
    fi
    log "Beta version detected, using build number: $BUILD_NUMBER"
elif [[ "$VERSION" == "dev"* ]]; then
    # For dev versions, use last production build number
    LAST_TAG=$(git describe --tags --abbrev=0 2>/dev/null || echo "")
    if [ -n "$LAST_TAG" ]; then
        BUILD_NUMBER=$(get_production_build_number "$LAST_TAG")
        log "Development version, using build number from tag $LAST_TAG: $BUILD_NUMBER"
    else
        # No tags found, fallback to build 1
        BUILD_NUMBER="1"
        log "Development version, no tags found, using build number: $BUILD_NUMBER"
    fi
else
    # For stable versions, use production build number based on latest tag
    BUILD_NUMBER=$(get_production_build_number "$VERSION")
    log "Stable version detected, calculated build number: $BUILD_NUMBER"
fi

# Setup paths
BUILD_DIR="build"

# Prepare build directory
log "Building $APP_BUNDLE_NAME version $VERSION (Build $BUILD_NUMBER)"
if [ "$DEV_BUILD" = true ]; then
    info "Dev installer: $CONFIGURATION configuration, $DEV_BUNDLE_ID, no auto-updates"
fi
mkdir -p "$BUILD_DIR"
find "$BUILD_DIR" -mindepth 1 -maxdepth 1 ! -name DerivedData -exec rm -rf {} +

create_installer "arm64" "AppleSilicon" "Apple Silicon"

if [ "$APPCAST" = true ]; then
    make_appcast
fi

# Summary
echo -e "\n${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${GREEN}✅ Build completed successfully!${NC}"
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}\n"

# List all created DMGs
for dmg in "$BUILD_DIR"/*.dmg; do
    if [ -f "$dmg" ]; then
        echo -e "📦 $(basename "$dmg")"
        echo -e "   📱 Version: ${GREEN}$VERSION${NC} (Build ${GREEN}$BUILD_NUMBER${NC})"
        [ "$DEV_BUILD" = true ] && echo -e "   🧪 ${YELLOW}Dev build${NC} - $DEV_BUNDLE_ID, separate library, no auto-updates"
        echo -e "   📏 Size: ${GREEN}$(du -h "$dmg" | cut -f1)${NC}"
        echo -e "   📋 SHA256: ${GREEN}$(cat "$dmg.sha256" | awk '{print $1}')${NC}"
        if [ "$BYPASS_NOTARY" = true ]; then
            if [ -n "$DEVELOPER_ID" ] && [ "$DEVELOPER_ID" != "-" ]; then
                echo -e "   ⚠️  ${YELLOW}Signed but not notarized${NC}"
            else
                echo -e "   ⚠️  ${YELLOW}Ad-hoc signed, not notarized${NC}"
            fi
        else
            echo -e "   ✅ Notarized and ready for distribution"
        fi
        echo ""
    fi
done

# Show bypass instructions if applicable
[ "$BYPASS_NOTARY" = true ] && print_bypass_instructions

# GitHub Actions outputs (for the first DMG found)
if [ -n "$GITHUB_ACTIONS" ]; then
    for dmg in "$BUILD_DIR"/*.dmg; do
        if [ -f "$dmg" ]; then
            {
                echo "dmg-path=$dmg"
                echo "dmg-name=$(basename "$dmg")"
                echo "version=$VERSION"
                echo "sha256=$(cat "$dmg.sha256" | awk '{print $1}')"
            } >> "$GITHUB_OUTPUT"
            break
        fi
    done
fi

log "Done!"

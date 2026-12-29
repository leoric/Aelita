# Sourced by build-installer.sh and build-local.sh.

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

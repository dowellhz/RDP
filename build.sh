#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build/module-cache
build_id="$(date -u +%Y%m%d-%H%M%S)"

build_app() {
    local title="$1" bundle_id="$2" source="$3" executable="$4"
    local app="build/$title.app" plist="build/$title.app/Contents/Info.plist"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp Assets/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
    cp -R Assets/Localizations/. "$app/Contents/Resources/"
    cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>$title</string>
<key>CFBundleIdentifier</key><string>$bundle_id</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleExecutable</key><string>$executable</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>36</string>
<key>CFBundleShortVersionString</key><string>0.2.34</string>
<key>RemoteWindowBuildID</key><string>$build_id</string>
<key>CFBundleIconFile</key><string>AppIcon.icns</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSLocalNetworkUsageDescription</key><string>Connect to Macs on the local network and display their remote desktops.</string>
<key>NSBonjourServices</key><array><string>_rfb._tcp</string></array>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
    local architectures=(arm64 x86_64)
    local arch
    for arch in "${architectures[@]}"; do
        swiftc -module-cache-path build/module-cache -swift-version 5 -O -target "$arch-apple-macosx14.0" \
            Sources/Shared/*.swift "$source"/*.swift -o "build/$executable-$arch"
    done
    lipo -create "build/$executable-arm64" "build/$executable-x86_64" -output "$app/Contents/MacOS/$executable"
    rm "build/$executable-arm64" "build/$executable-x86_64"
    if [ "$executable" = RemoteWindow ]; then
        for arch in "${architectures[@]}"; do
            swiftc -module-cache-path build/module-cache -swift-version 5 -O -target "$arch-apple-macosx14.0" \
                Sources/Shared/LocalCLI.swift Sources/CLI/main.swift -o "build/rdp-$arch"
        done
        lipo -create build/rdp-arm64 build/rdp-x86_64 -output "$app/Contents/MacOS/rdp"
        rm build/rdp-arm64 build/rdp-x86_64
        codesign --force --sign "${REMOTE_WINDOW_SIGN_IDENTITY:--}" "$app/Contents/MacOS/rdp"
        ln -sfn 'Remote Window.app/Contents/MacOS/rdp' build/rdp
    fi
    codesign --force --sign "${REMOTE_WINDOW_SIGN_IDENTITY:--}" "$app"
}
build_app "Remote Window" "local.remotewindow.viewer" Sources/Viewer RemoteWindow
build_app "Remote Window Host" "local.remotewindow.host" Sources/Host RemoteWindowHost

#!/bin/sh
# Builds "build/rdesk Server.app" (menu bar, shares this Mac) and "build/rdesk Viewer.app"
# (connects to a server). As apps, macOS grants Screen Recording / Accessibility /
# Microphone to rdesk itself rather than to whatever launched it.
#
#   ./make-app.sh                 build both
#   ./make-app.sh viewer          ... and install the viewer into ~/Applications here
#   ./make-app.sh server <host>   ... and install + restart the server on <host> over ssh
set -e
cd "$(dirname "$0")"
# Universal, so the same app runs on Apple silicon and Intel Macs.
swift build -c release --arch arm64 --arch x86_64
[ -e icons/Server.icns ] && [ -e icons/Viewer.icns ] || swift icons/make-icons.swift

# Sign with the self-signed certificate when it exists, so the permissions granted to
# rdesk survive rebuilds; an ad-hoc signature would lose them every time.
KC="$HOME/Library/Keychains/rdesk-signing.keychain-db"
[ -e "$KC" ] && security unlock-keychain -p rdesk "$KC"

mkapp() {   # name, bundle id, mode, menu-bar-only, icon
    app="build/$1.app"
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS"
    cp .build/release/rdesk "$app/Contents/MacOS/rdesk"
    mkdir -p "$app/Contents/Resources"
    cp "icons/$5.icns" "$app/Contents/Resources/AppIcon.icns"
    cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$2</string>
  <key>CFBundleName</key><string>$1</string>
  <key>CFBundleExecutable</key><string>rdesk</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.1</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSUIElement</key><$4/>
  <key>RDMode</key><string>$3</string>
  <key>NSAudioCaptureUsageDescription</key><string>rdesk turns the remote microphone into an input device for apps on this Mac.</string>
  <key>NSMicrophoneUsageDescription</key><string>rdesk sends your microphone to the remote Mac.</string>
  <key>NSLocalNetworkUsageDescription</key><string>rdesk finds and connects to Macs on your network.</string>
  <key>NSBonjourServices</key><array><string>_rdesk._tcp</string></array>
</dict></plist>
PLIST
    if [ -e "$KC" ]; then
        codesign --force --sign "rdesk self-signed" --keychain "$KC" --identifier "$2" "$app"
    else
        codesign --force --sign - --identifier "$2" "$app"
    fi
    echo "built $app"
}
mkapp "rdesk Server" local.rdesk server true Server
mkapp "rdesk Viewer" local.rdesk.viewer viewer false Viewer

case "$1" in
viewer)
    mkdir -p ~/Applications
    rm -rf ~/Applications/"rdesk Viewer.app"
    cp -R "build/rdesk Viewer.app" ~/Applications/
    echo "installed ~/Applications/rdesk Viewer.app"
    ;;
server)
    ssh "$2" 'pkill -x rdesk && sleep 2; pkill -9 -x rdesk; mkdir -p ~/Applications; rm -rf ~/Applications/"rdesk Server.app" /tmp/rdesk.log'
    scp -qr "build/rdesk Server.app" "$2:Applications/"
    ssh "$2" 'open -n ~/Applications/"rdesk Server.app" --stdout /tmp/rdesk.log --stderr /tmp/rdesk.log'
    echo "installed and started the server on $2 (log: /tmp/rdesk.log there)"
    ;;
esac

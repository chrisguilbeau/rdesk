#!/bin/sh
# Builds build/rdesk.app: a menu bar app that shares this Mac and connects to others.
# As an app, macOS grants Screen Recording / Accessibility / Microphone to rdesk itself
# rather than to whatever launched it.
#
#   ./make-app.sh                    build
#   ./make-app.sh install            ... and install into ~/Applications here, and open it
#   ./make-app.sh install <host>     ... and install on <host> over ssh, and open it there
#
# Installing quits a running rdesk and replaces the older "rdesk Server" and "rdesk Viewer".
set -e
cd "$(dirname "$0")"
# Universal, so the same app runs on Apple silicon and Intel Macs.
swift build -c release --arch arm64 --arch x86_64
[ -e icons/Viewer.icns ] || swift icons/make-icons.swift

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
    cp icons/Server.icns icons/Viewer.icns "$app/Contents/Resources/"
    cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$2</string>
  <key>CFBundleName</key><string>$1</string>
  <key>CFBundleExecutable</key><string>rdesk</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.4.0</string>
  <key>CFBundleVersion</key><string>3</string>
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
mkapp "rdesk" local.rdesk app true rdesk

PREPARE='pkill -x rdesk && sleep 2; pkill -9 -x rdesk; mkdir -p ~/Applications; rm -rf ~/Applications/rdesk.app ~/Applications/"rdesk Server.app" ~/Applications/"rdesk Viewer.app" /tmp/rdesk.log'
if [ "$1" = install ] && [ -n "$2" ]; then
    ssh "$2" "$PREPARE"
    scp -qr build/rdesk.app "$2:Applications/"
    ssh "$2" 'open -n ~/Applications/rdesk.app --stdout /tmp/rdesk.log --stderr /tmp/rdesk.log --args --background'
    echo "installed and opened rdesk on $2 (log: /tmp/rdesk.log there)"
elif [ "$1" = install ]; then
    sh -c "$PREPARE" || true
    cp -R build/rdesk.app ~/Applications/
    open ~/Applications/rdesk.app
    echo "installed and opened ~/Applications/rdesk.app"
fi

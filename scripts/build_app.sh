#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="MacMira"
APP_BUNDLE="${ROOT_DIR}/dist/${APP_NAME}.app"
CONTENTS="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS}/MacOS"
RESOURCES_DIR="${CONTENTS}/Resources"

cd "${ROOT_DIR}"
swift build -c release --product MacMiraApp

BIN_PATH="$(swift build -c release --show-bin-path)/MacMiraApp"

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"
cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"

ICONSET_DIR="${ROOT_DIR}/dist/AppIcon.iconset"
rm -rf "${ICONSET_DIR}"
swift "${ROOT_DIR}/scripts/generate_icon.swift" "${ICONSET_DIR}"
iconutil -c icns "${ICONSET_DIR}" -o "${RESOURCES_DIR}/AppIcon.icns"
rm -rf "${ICONSET_DIR}"

cat > "${CONTENTS}/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>MacMira</string>
    <key>CFBundleIdentifier</key>
    <string>com.macmira.app</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleName</key>
    <string>MacMira</string>
    <key>CFBundleDisplayName</key>
    <string>MacMira</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.2</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>MacMira captures your display to stream it over Wi-Fi to your TV.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>MacMira captures audio from apps shown on your TV so their sound plays on the TV instead of your Mac speakers.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>MacMira discovers and streams to DLNA and Miracast TVs on your local Wi-Fi network.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_display._tcp</string>
    </array>
</dict>
</plist>
EOF

codesign --force --deep --sign - "${APP_BUNDLE}" >/dev/null 2>&1 || true
echo "Built ${APP_BUNDLE}"

if [[ "${1:-}" == "--install" ]]; then
    INSTALL_DST="/Applications/${APP_NAME}.app"
    rm -rf "${INSTALL_DST}"
    cp -R "${APP_BUNDLE}" "${INSTALL_DST}"
    echo "Installed ${INSTALL_DST}"
fi

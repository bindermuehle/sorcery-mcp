#!/bin/bash
# Builds "Sorcery Scanner.app" next to this script. The bundle is needed for camera access:
# macOS asks for permission only for apps with NSCameraUsageDescription, and offers the iPhone
# (Continuity Camera) only to apps with NSCameraUseContinuityCameraDeviceType.
#   ./build-app.sh              for this Mac
#   ./build-app.sh --universal  for Apple Silicon and Intel, e.g. for a release
# Signed for other Macs (an Apple Developer account's "Developer ID Application" certificate):
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" ./build-app.sh --universal
# and notarized by Apple, so macOS opens it without a warning, with a profile stored once by
# `xcrun notarytool store-credentials <profile>`:
#   SIGN_IDENTITY="…" NOTARY_PROFILE=<profile> ./build-app.sh --universal
# Both write Sorcery-Scanner.zip for the release. A signed app gets the release bundle
# identifier, io.github.bindermuehle.sorceryscanner; BUNDLE_ID sets another.
set -euo pipefail
cd "$(dirname "$0")"
flags=(-c release)
if [ "${1:-}" = "--universal" ]; then flags+=(--arch arm64 --arch x86_64); fi
swift build "${flags[@]}"
# The output folder differs between toolchains and for universal builds: ask swift.
binary="$(swift build "${flags[@]}" --show-bin-path)/SorceryScan"
app="Sorcery Scanner.app"
# Local builds keep their own identifier, so macOS keeps their camera permission apart from
# the released app's.
if [ -n "${SIGN_IDENTITY:-}" ]; then
    bundle_id="${BUNDLE_ID:-io.github.bindermuehle.sorceryscanner}"
else
    bundle_id="${BUNDLE_ID:-local.sorcery-mcp.scanner}"
fi
rm -rf "./$app"
mkdir -p "./$app/Contents/MacOS"
cp "$binary" "./$app/Contents/MacOS/sorcery-scan"
# The icon, made from icon/icon-1024.png in the sizes macOS wants.
iconset="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$iconset"
for px in 16 32 128 256 512; do
    sips -z $px $px icon/icon-1024.png --out "$iconset/icon_${px}x${px}.png" >/dev/null
    sips -z $((px * 2)) $((px * 2)) icon/icon-1024.png --out "$iconset/icon_${px}x${px}@2x.png" >/dev/null
done
mkdir -p "./$app/Contents/Resources"
iconutil -c icns "$iconset" -o "./$app/Contents/Resources/AppIcon.icns"
# The fingerprint index (recognition needs only this, not the reference images) and the card database.
mkdir -p "./$app/Contents/Resources"
cp index/fingerprints.json index/fingerprints.bin index/cards.json "./$app/Contents/Resources/"
cat > "./$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>sorcery-scan</string>
    <key>CFBundleIdentifier</key><string>$bundle_id</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleName</key><string>Sorcery Scanner</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.4.0</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSCameraUsageDescription</key><string>The scanner recognizes Sorcery cards you hold in front of the camera.</string>
    <key>NSCameraUseContinuityCameraDeviceType</key><true/>
    <key>NSLocalNetworkUsageDescription</key><string>The scanner talks to the collection service you set up, e.g. on your network or VPN.</string>
    <!-- Web collections are often plain http behind a VPN (sorcery-db: http://10.8.0.1:5180). The URL is
         the user's own setting, so http is allowed. -->
    <key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
</dict>
</plist>
PLIST
zip="Sorcery-Scanner.zip"
if [ -z "${SIGN_IDENTITY:-}" ]; then
    # Ad-hoc signature: enough to run locally and to get a camera permission prompt.
    codesign --force --sign - "./$app"
    echo "Built $(pwd)/$app"
    exit 0
fi
# Hardened runtime and a secure timestamp: notarization requires both.
codesign --force --options runtime --timestamp --entitlements SorceryScanner.entitlements \
    --sign "$SIGN_IDENTITY" "./$app"
codesign --verify --strict --verbose=1 "./$app"
rm -f "$zip"
ditto -c -k --keepParent "./$app" "$zip"
if [ -n "${NOTARY_PROFILE:-}" ]; then
    xcrun notarytool submit "$zip" --keychain-profile "$NOTARY_PROFILE" --wait
    # The ticket goes into the app, so it opens offline too; then zip it again.
    xcrun stapler staple "./$app"
    rm -f "$zip"
    ditto -c -k --keepParent "./$app" "$zip"
    spctl --assess --type execute --verbose "./$app"
fi
echo "Built $(pwd)/$app and $(pwd)/$zip"

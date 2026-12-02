#!/bin/zsh
# Builds the ready-to-use download: universal app, Developer ID signed, in a notarized, stapled DMG.
#
#   CR_TEAM=<team id> CR_ASC_KEY_ID=<key id> CR_ASC_ISSUER=<issuer uuid> scripts/release.sh
#
# Needs a "Developer ID Application" certificate in the login keychain (Xcode → Settings →
# Accounts → Manage Certificates → + → Developer ID Application) and an App Store Connect API
# key at ~/.appstoreconnect/private_keys/AuthKey_<key id>.p8 (or CR_ASC_KEY_PATH).
set -euo pipefail
cd "$(dirname "$0")/.."
TEAM=${CR_TEAM:?set CR_TEAM to your Apple team id}
KEY_ID=${CR_ASC_KEY_ID:?set CR_ASC_KEY_ID}
ISSUER=${CR_ASC_ISSUER:?set CR_ASC_ISSUER}
KEY_PATH=${CR_ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_$KEY_ID.p8}
IDENTITY="Developer ID Application"
security find-identity -v -p codesigning | grep -q "$IDENTITY" || { echo "No '$IDENTITY' certificate in the keychain."; exit 1; }
VERSION=$(sed -n 's/.*MARKETING_VERSION: "\(.*\)".*/\1/p' project.yml | head -1)
command -v xcodegen >/dev/null && xcodegen generate >/dev/null

echo "▸ Building ClassRecorder $VERSION (universal, Developer ID)"
rm -rf build/release
xcodebuild -project ClassRecorder.xcodeproj -scheme ClassRecorder -configuration Release \
  -derivedDataPath build/release -destination 'generic/platform=macOS' \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" \
  OTHER_CODE_SIGN_FLAGS="--timestamp" CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO build -quiet
APP=build/release/Build/Products/Release/ClassRecorder.app
codesign --verify --deep --strict --verbose=2 "$APP"
lipo -archs "$APP/Contents/MacOS/ClassRecorder"

echo "▸ Packaging DMG"
mkdir -p dist
DMG=dist/ClassRecorder-$VERSION.dmg
STAGE=$(mktemp -d)
ditto "$APP" "$STAGE/ClassRecorder.app"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname "ClassRecorder" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
rm -rf "$STAGE"
codesign --sign "$IDENTITY" --timestamp "$DMG"

echo "▸ Notarizing (usually 1–5 minutes)"
xcrun notarytool submit "$DMG" --key "$KEY_PATH" --key-id "$KEY_ID" --issuer "$ISSUER" --wait
xcrun stapler staple "$DMG"

echo "▸ Verifying like a downloaded file"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
xcrun stapler validate "$DMG"
shasum -a 256 "$DMG"
echo "✓ $DMG"

#!/bin/zsh
# Builds a universal Release, signs it with the stable "OpticCue Self-Signed" identity, and makes the DMG.
#
# Why: ad-hoc signatures change on every build, so macOS treats each upgrade as a different app and the
# Screen Recording / Accessibility grants stop matching. A fixed certificate keeps the designated requirement
#   identifier "com.sinofgreed.opticcue" and certificate leaf = H"<cert sha1>"
# identical across versions, so grants survive upgrades.
#
# The identity lives OUTSIDE the repo in ~/Library/Application Support/OpticCueSigning (private key + a dedicated
# keychain). Never commit it, and back it up: losing it changes the signature and users must re-grant once.
set -euo pipefail
cd "$(dirname "$0")/.."

SIGN_DIR="$HOME/Library/Application Support/OpticCueSigning"
KEYCHAIN="$SIGN_DIR/opticcue-signing.keychain-db"
[[ -f "$KEYCHAIN" ]] || { echo "Signing keychain not found at $KEYCHAIN" >&2; exit 1; }
IDENTITY=$(openssl x509 -in "$SIGN_DIR/cert.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')
VERSION=$(grep -m1 'MARKETING_VERSION' project.yml | sed 's/.*"\(.*\)".*/\1/')

xcodegen generate >/dev/null
rm -rf build
xcodebuild -project OpticCue.xcodeproj -scheme OpticCue -configuration Release -derivedDataPath build \
  -destination 'generic/platform=macOS' ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO clean build | grep -E "error:|BUILD"

APP=build/Build/Products/Release/OpticCue.app
security unlock-keychain -p "$(cat "$SIGN_DIR/keychain-password")" "$KEYCHAIN"
codesign --force --deep --sign "$IDENTITY" --keychain "$KEYCHAIN" \
  --entitlements Sources/OpticCue.entitlements --timestamp=none "$APP"
codesign --verify --deep --strict "$APP"
REQ=$(codesign -dr - "$APP" 2>&1 | grep designated)
echo "$REQ"
[[ "$REQ" == *"certificate leaf"* ]] || { echo "Not signed with the stable identity" >&2; exit 1; }

STAGE=build/dmg-stage
mkdir -p "$STAGE" && cp -R "$APP" "$STAGE/" && ln -s /Applications "$STAGE/Applications"
hdiutil create -volname OpticCue -srcfolder "$STAGE" -ov -format UDZO "build/OpticCue-$VERSION.dmg" >/dev/null 2>&1
shasum -a 256 "build/OpticCue-$VERSION.dmg"

#!/usr/bin/env bash
# Build, sign, notarize and staple a universal RemoteMac.app, then zip it for distribution.
# Used by .github/workflows/release.yml and runnable locally.
#
# Required environment:
#   NOTARY_KEY_PATH   path to the App Store Connect API key (.p8)
#   NOTARY_KEY_ID     its key ID
#   NOTARY_ISSUER_ID  the issuer ID
# Optional:
#   VERSION           marketing version, e.g. 1.2.3 (default: from project.yml)
#   BUILD_NUMBER      CFBundleVersion (default: 1)
#   SIGN_IDENTITY     codesign identity (default: "Developer ID Application")
#   TEAM_ID           Apple team ID (default: 792V9HMJW3)
#   KEYCHAIN          keychain holding the identity (CI uses a temporary one)
#   SKIP_NOTARIZE=1   build and sign only (for a quick local check)
set -euo pipefail

cd "$(dirname "$0")/.."
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application}"
TEAM_ID="${TEAM_ID:-792V9HMJW3}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
DERIVED="build/release"
DIST="dist"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '::error::%s\n' "$*" >&2; exit 1; }

if [[ "${SKIP_NOTARIZE:-}" != 1 ]]; then
  : "${NOTARY_KEY_PATH:?NOTARY_KEY_PATH is required}"
  : "${NOTARY_KEY_ID:?NOTARY_KEY_ID is required}"
  : "${NOTARY_ISSUER_ID:?NOTARY_ISSUER_ID is required}"
  [[ -f "$NOTARY_KEY_PATH" ]] || fail "API key not found at $NOTARY_KEY_PATH"
fi

log "Generating Xcode project"
xcodegen generate

version_args=()
[[ -n "${VERSION:-}" ]] && version_args+=("MARKETING_VERSION=$VERSION")
sign_flags="--timestamp"
[[ -n "${KEYCHAIN:-}" ]] && sign_flags+=" --keychain $KEYCHAIN"

log "Building universal Release (version ${VERSION:-from project.yml}, build $BUILD_NUMBER)"
rm -rf "$DERIVED"
mkdir -p "$(dirname "$DERIVED")"   # the log lives next to it; build/ doesn't exist on a fresh checkout
set -o pipefail
xcodebuild build \
  -project RemoteMac.xcodeproj -scheme RemoteMac -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$SIGN_IDENTITY" DEVELOPMENT_TEAM="$TEAM_ID" \
  OTHER_CODE_SIGN_FLAGS="$sign_flags" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" ${version_args[@]+"${version_args[@]}"} \
  | tee "$DERIVED.log" | grep -E "error:|warning: .*(sign|entitle)|BUILD (SUCCEEDED|FAILED)" || true
grep -q "BUILD SUCCEEDED" "$DERIVED.log" || fail "xcodebuild failed (see $DERIVED.log)"

APP="$DERIVED/Build/Products/Release/RemoteMac.app"
[[ -d "$APP" ]] || fail "missing $APP"

log "Verifying signature"
codesign --verify --deep --strict --verbose=2 "$APP"
info="$(codesign -dvv "$APP" 2>&1)"
grep -q "Authority=Developer ID Application" <<<"$info" || fail "not signed with a Developer ID Application certificate"
grep -q "TeamIdentifier=$TEAM_ID" <<<"$info" || fail "unexpected team (want $TEAM_ID)"
grep -q "flags=.*runtime" <<<"$info" || fail "hardened runtime is not enabled"
grep -q "Timestamp=" <<<"$info" || fail "signature has no secure timestamp"
codesign -d --entitlements :- "$APP" 2>/dev/null | grep -q "com.apple.security.automation.apple-events" \
  || fail "apple-events entitlement missing"
[[ "$(lipo -archs "$APP/Contents/MacOS/RemoteMac")" == *arm64* && "$(lipo -archs "$APP/Contents/MacOS/RemoteMac")" == *x86_64* ]] \
  || fail "binary is not universal"
grep "Authority=Developer ID Application" <<<"$info"

APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
mkdir -p "$DIST"
ZIP="$DIST/RemoteMac-$APP_VERSION.zip"
rm -f "$ZIP"

if [[ "${SKIP_NOTARIZE:-}" == 1 ]]; then
  ditto -c -k --keepParent "$APP" "$ZIP"
  log "Built (not notarized): $ZIP"
  exit 0
fi

log "Submitting to Apple notary service (waits for the result)"
SUBMIT_ZIP="$DERIVED/RemoteMac-notarize.zip"
ditto -c -k --keepParent "$APP" "$SUBMIT_ZIP"
result="$(xcrun notarytool submit "$SUBMIT_ZIP" \
  --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" \
  --wait --timeout 30m --output-format json)" || true
echo "$result"
status="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("status",""))' "$result" 2>/dev/null || true)"
sub_id="$(/usr/bin/python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("id",""))' "$result" 2>/dev/null || true)"
if [[ "$status" != "Accepted" ]]; then
  if [[ -n "$sub_id" ]]; then
    xcrun notarytool log "$sub_id" --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" || true
  fi
  fail "notarization status: ${status:-unknown}"
fi

log "Stapling the notarization ticket"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP" 2>&1 | tee /dev/stderr | grep -q "source=Notarized Developer ID" \
  || fail "Gatekeeper does not accept the app as notarized"

ditto -c -k --keepParent "$APP" "$ZIP"
( cd "$DIST" && shasum -a 256 "$(basename "$ZIP")" > "$(basename "$ZIP").sha256" )
log "Done: $ZIP"
cat "$ZIP.sha256"

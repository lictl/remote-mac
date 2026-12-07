#!/usr/bin/env bash
# Create / renew the Developer ID Application certificate used to sign RemoteMac releases.
#
#   scripts/developer-id.sh csr
#       Creates a private key and a certificate signing request in ~/.remotemac-signing/.
#       Upload the .certSigningRequest at developer.apple.com › Certificates › + ›
#       "Developer ID Application" (G2 Sub-CA). Only the Account Holder can do this.
#
#   scripts/developer-id.sh install ~/Downloads/developerID_application.cer
#       Builds a password-protected .p12 from the key + certificate, imports it into the
#       login keychain (for local release builds) and uploads it to the GitHub repo as the
#       MACOS_CERT_P12 / MACOS_CERT_PASSWORD Actions secrets.
#
#   scripts/developer-id.sh status
#       Lists the team's Developer ID Application certificates and their expiry (read-only,
#       via the App Store Connect API).
#
#   scripts/developer-id.sh renew
#       The whole renewal without the browser: new key + CSR, submitted through the App Store
#       Connect API (fastlane), certificate downloaded, then `install`. The previous key is
#       archived only after Apple issues the new certificate.
#       Apple only lets the **Account Holder** create Developer ID certificates; a team API key
#       is refused. Use the Account Holder's *individual* key (App Store Connect > your profile >
#       Individual API Key) with ASC_INDIVIDUAL=1. If Apple refuses anyway: `csr` + portal + `install`.
#
#   API key (status / renew): ASC_KEY_ID, ASC_KEY_PATH (default ~/AuthKey_<ASC_KEY_ID>.p8) and,
#   for a team key, ASC_ISSUER_ID (or ASC_ISSUER_ID_FILE, default ~/issuer_id). ASC_INDIVIDUAL=1
#   marks an individual key (no issuer). If ASC_KEY_ID is unset and exactly one ~/AuthKey_*.p8
#   exists, it is used.
#     ASC_INDIVIDUAL=1 ASC_KEY_ID=XXXXXXXXXX scripts/developer-id.sh renew
#
# The private key never leaves this Mac except inside the encrypted .p12 secret.
set -euo pipefail

DIR="$HOME/.remotemac-signing"
KEY="$DIR/developer-id.key"
CSR="$DIR/RemoteMac-DeveloperID.certSigningRequest"
REPO="${REPO:-lictl/remote-mac}"
OPENSSL=/usr/bin/openssl   # LibreSSL: produces a .p12 that macOS `security import` accepts

# New private key + CSR at the given paths (an existing key is reused, never overwritten).
make_csr() {
  local key="$1" csr="$2"
  if [[ ! -e "$key" ]]; then
    (umask 077; "$OPENSSL" genrsa -out "$key" 2048 2>/dev/null)
  fi
  "$OPENSSL" req -new -key "$key" -out "$csr" -subj "/CN=RemoteMac Developer ID/C=US"
}

# App Store Connect API key for status / renew -> exports ASC_KEY_ID / ASC_ISSUER_ID / ASC_KEY_PATH.
resolve_api_key() {
  if [[ -z "${ASC_KEY_ID:-}" ]]; then
    shopt -s nullglob; local keys=("$HOME"/AuthKey_*.p8); shopt -u nullglob
    [[ ${#keys[@]} -eq 1 ]] || { echo "Set ASC_KEY_ID (found ${#keys[@]} ~/AuthKey_*.p8 files)."; exit 1; }
    ASC_KEY_ID="$(basename "${keys[0]}" .p8)"; ASC_KEY_ID="${ASC_KEY_ID#AuthKey_}"
  fi
  ASC_KEY_PATH="${ASC_KEY_PATH:-$HOME/AuthKey_${ASC_KEY_ID}.p8}"
  [[ -f "$ASC_KEY_PATH" ]] || { echo "API key not found at $ASC_KEY_PATH"; exit 1; }
  if [[ "${ASC_INDIVIDUAL:-}" != 1 && -z "${ASC_ISSUER_ID:-}" ]]; then
    local f="${ASC_ISSUER_ID_FILE:-$HOME/issuer_id}"
    [[ -f "$f" ]] || { echo "Set ASC_ISSUER_ID (or put it in $f)."; exit 1; }
    ASC_ISSUER_ID="$(tr -d '[:space:]' < "$f")"
  fi
  export ASC_KEY_ID ASC_KEY_PATH ASC_INDIVIDUAL="${ASC_INDIVIDUAL:-}" ASC_ISSUER_ID="${ASC_ISSUER_ID:-}"
}

run_lane() {
  command -v fastlane >/dev/null || { echo "fastlane is required: brew install fastlane"; exit 1; }
  ( cd "$(dirname "$0")/.." && FASTLANE_SKIP_UPDATE_CHECK=1 FASTLANE_HIDE_CHANGELOG=1 \
      FASTLANE_DISABLE_COLORS=1 fastlane mac "$@" )
}

case "${1:-}" in
  csr)
    mkdir -p "$DIR"; chmod 700 "$DIR"
    [[ -e "$KEY" ]] && echo "Key already exists at $KEY; reusing it."
    make_csr "$KEY" "$CSR"
    echo "CSR: $CSR"
    echo "Upload it at https://developer.apple.com/account/resources/certificates/add (Developer ID Application)."
    ;;
  install)
    CER="${2:?usage: $0 install path/to/developerID_application.cer}"
    [[ -f "$KEY" ]] || { echo "No private key at $KEY. Run '$0 csr' first."; exit 1; }
    PEM="$DIR/developer-id.pem"
    "$OPENSSL" x509 -inform DER -in "$CER" -out "$PEM" 2>/dev/null || cp "$CER" "$PEM"
    # The certificate must belong to our private key.
    [[ "$("$OPENSSL" x509 -noout -modulus -in "$PEM" | shasum)" == "$("$OPENSSL" rsa -noout -modulus -in "$KEY" 2>/dev/null | shasum)" ]] \
      || { echo "This certificate does not match $KEY."; exit 1; }
    "$OPENSSL" x509 -noout -subject -enddate -in "$PEM"
    PASS="$("$OPENSSL" rand -hex 24)"
    P12="$DIR/developer-id.p12"
    (umask 077; "$OPENSSL" pkcs12 -export -inkey "$KEY" -in "$PEM" -name "RemoteMac Developer ID" \
      -out "$P12" -passout "pass:$PASS")
    security import "$P12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$PASS" \
      -T /usr/bin/codesign -T /usr/bin/security
    base64 -i "$P12" | gh secret set MACOS_CERT_P12 -R "$REPO"
    printf '%s' "$PASS" | gh secret set MACOS_CERT_PASSWORD -R "$REPO"
    echo "Imported into the login keychain and uploaded MACOS_CERT_P12 / MACOS_CERT_PASSWORD to $REPO."
    security find-identity -v -p codesigning | grep "Developer ID Application" || true
    ;;
  status)
    resolve_api_key
    out="$(run_lane developer_id_status 2>&1)" || { echo "$out" | tail -20; exit 1; }
    grep "DEVID" <<<"$out" | sed 's/^.*DEVID /  /'
    ;;
  renew)
    resolve_api_key
    mkdir -p "$DIR"; chmod 700 "$DIR"
    STAMP="$(date +%Y%m%d-%H%M%S)"
    WORK="$DIR/renew-$STAMP"; mkdir -m 700 "$WORK"
    make_csr "$WORK/developer-id.key" "$WORK/request.certSigningRequest"
    echo "Submitting the CSR to Apple (Developer ID Application, G2)..."
    if ! run_lane developer_id_create csr:"$WORK/request.certSigningRequest" out:"$WORK/developer-id.cer"; then
      echo "Apple did not issue a certificate (see above). Nothing was changed; your current key is untouched."
      echo "If it says 'only ... the Account Holder': use the Account Holder's individual API key (ASC_INDIVIDUAL=1)."
      echo "Fallback: scripts/developer-id.sh csr, upload it in the portal, then scripts/developer-id.sh install <cer>."
      rm -rf "$WORK"; exit 1
    fi
    # Issued: archive the previous key/cert, switch to the new ones, then install.
    if [[ -e "$KEY" ]]; then
      mkdir -m 700 -p "$DIR/archive/$STAMP"
      for f in developer-id.key developer-id.pem developer-id.p12 RemoteMac-DeveloperID.certSigningRequest; do
        if [[ -e "$DIR/$f" ]]; then mv "$DIR/$f" "$DIR/archive/$STAMP/"; fi
      done
      echo "Previous key archived in $DIR/archive/$STAMP"
    fi
    mv "$WORK/developer-id.key" "$KEY"
    mv "$WORK/request.certSigningRequest" "$CSR"
    CER="$DIR/developer-id-$STAMP.cer"; mv "$WORK/developer-id.cer" "$CER"; rmdir "$WORK"
    "$0" install "$CER"
    ;;
  *)
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 1 ;;
esac

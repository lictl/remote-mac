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
# The private key never leaves this Mac except inside the encrypted .p12 secret.
set -euo pipefail

DIR="$HOME/.remotemac-signing"
KEY="$DIR/developer-id.key"
CSR="$DIR/RemoteMac-DeveloperID.certSigningRequest"
REPO="${REPO:-lictl/remote-mac}"
OPENSSL=/usr/bin/openssl   # LibreSSL: produces a .p12 that macOS `security import` accepts

case "${1:-}" in
  csr)
    mkdir -p "$DIR"; chmod 700 "$DIR"
    if [[ -e "$KEY" ]]; then
      echo "Key already exists at $KEY (move it away to start over)."
    else
      (umask 077; "$OPENSSL" genrsa -out "$KEY" 2048 2>/dev/null)
    fi
    "$OPENSSL" req -new -key "$KEY" -out "$CSR" -subj "/CN=RemoteMac Developer ID/C=US"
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
  *)
    sed -n '2,16p' "$0"; exit 1 ;;
esac

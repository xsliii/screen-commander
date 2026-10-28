#!/bin/bash
# Creates a self-signed code signing identity "Screen Commander Local" in the login keychain
# and writes Configs/Signing.local.xcconfig so Xcode builds use it.
#
# Why: with ad-hoc signing (CODE_SIGN_IDENTITY "-") every rebuild gets a new signature and
# macOS forgets the Accessibility permission. A stable certificate keeps it across rebuilds.
#
# Run once, interactively (macOS asks for your password to trust the certificate):
#   scripts/create-signing-identity.sh
set -euo pipefail

NAME="Screen Commander Local"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCAL_XCCONFIG="$ROOT/Configs/Signing.local.xcconfig"
KEYCHAIN="$(security default-keychain -d user | tr -d ' "')"
OPENSSL=/usr/bin/openssl   # LibreSSL: its PKCS#12 output is readable by `security import`

write_xcconfig() {
    if [[ -f "$LOCAL_XCCONFIG" ]] && grep -q "$NAME" "$LOCAL_XCCONFIG"; then
        echo "Configs/Signing.local.xcconfig ist bereits eingerichtet."
        return
    fi
    printf 'SC_CODE_SIGN_IDENTITY = %s\n' "$NAME" > "$LOCAL_XCCONFIG"
    echo "Configs/Signing.local.xcconfig geschrieben."
}

if security find-identity -v -p codesigning "$KEYCHAIN" | grep -q "\"$NAME\""; then
    echo "Identität \"$NAME\" existiert bereits."
    write_xcconfig
    exit 0
fi

if security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
    echo "Zertifikat \"$NAME\" ist vorhanden, aber nicht als gültige Signatur-Identität." >&2
    echo "Bitte in der Schlüsselbundverwaltung löschen (Zertifikat + privater Schlüssel) und erneut ausführen." >&2
    exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
P12_PASS="$(uuidgen)"

cat > "$TMP/cert.cnf" <<EOF
[ req ]
distinguished_name = dn
prompt = no
x509_extensions = ext

[ dn ]
CN = $NAME

[ ext ]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

echo "Erzeuge Schlüssel und Zertifikat ..."
"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 \
    -config "$TMP/cert.cnf" -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
"$OPENSSL" pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
    -out "$TMP/identity.p12" -passout "pass:$P12_PASS"

echo "Importiere in $KEYCHAIN ..."
security import "$TMP/identity.p12" -k "$KEYCHAIN" -P "$P12_PASS" -f pkcs12 \
    -T /usr/bin/codesign -T /usr/bin/security

echo "Markiere als vertrauenswürdig für Code-Signierung (Passwort-Abfrage möglich) ..."
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP/cert.pem"

# Optional: lets codesign use the key without a keychain prompt during xcodebuild.
echo
read -r -s -p "Anmelde-Passwort für den Schlüsselbund (leer = überspringen, codesign fragt dann einmal nach): " KC_PASS || true
echo
if [[ -n "${KC_PASS:-}" ]]; then
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" \
        -D "$NAME" -t private "$KEYCHAIN" >/dev/null \
        || echo "Partition-Liste konnte nicht gesetzt werden – codesign fragt beim ersten Build nach (\"Immer erlauben\")."
fi

if ! security find-identity -v -p codesigning "$KEYCHAIN" | grep -q "\"$NAME\""; then
    echo "Identität wurde importiert, ist aber nicht gültig für Code-Signierung." >&2
    security find-identity -p codesigning "$KEYCHAIN" >&2
    exit 1
fi

write_xcconfig
echo
echo "Fertig. Jetzt neu bauen (xcodegen generate && xcodebuild ...) und die Bedienungshilfen-Berechtigung"
echo "einmal erteilen. Falls ein alter Eintrag \"Screen Commander\" existiert: entfernen und neu hinzufügen."

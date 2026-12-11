#!/bin/sh
# Creates a self-signed code-signing identity in the login keychain. Signing every build with it keeps
# the app's designated requirement stable, so macOS keeps the Accessibility grant across rebuilds.
# Run once per Mac.
set -eu
name="Starboard Local Signing"
if security find-certificate -c "$name" >/dev/null 2>&1; then
    echo "$name already exists"
    exit 0
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/cert.conf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$tmp/cert.conf" \
    -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2>/dev/null
# System LibreSSL, not Homebrew OpenSSL 3: its PKCS#12 defaults are ones the keychain can import.
/usr/bin/openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -name "$name" \
    -passout pass:transient -out "$tmp/identity.p12"
security import "$tmp/identity.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P transient -T /usr/bin/codesign
echo "created $name"

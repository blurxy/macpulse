#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
swift build "$@" -c release
binary="$(swift build "$@" -c release --show-bin-path)/MacPulse"
bundle=build/MacPulse.app
mkdir -p "$bundle/Contents/MacOS"
install -m 755 "$binary" "$bundle/Contents/MacOS/MacPulse"
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleExecutable</key><string>MacPulse</string>
    <key>CFBundleIdentifier</key><string>app.macpulse.monitor</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>MacPulse</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>2.0</string>
    <key>CFBundleVersion</key><string>2</string>
    <key>LSMinimumSystemVersion</key><string>14.4</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSLocalNetworkUsageDescription</key><string>MacPulse exchanges optional Fleet summaries with your paired tailnet machines.</string>
</dict>
</plist>
PLIST
# Restrict signing to the exact named identity in the login keychain.
# The helper imports and checks its access with user interaction disabled.
identity="MacPulse Local Signing"
keychain="$HOME/Library/Keychains/login.keychain-db"
private="$(mktemp -d "$(pwd)/build/.macpulse-signing.XXXXXXXX")"
trap 'rm -rf "$private"' EXIT
trap 'exit 1' HUP INT TERM
umask 077
/usr/bin/clang -framework Security -framework CoreFoundation -Wno-deprecated-declarations \
    scripts/local-signing.c -o "$private/keychain"
find_signer() {
    /usr/bin/security find-certificate -a -c "$identity" -Z "$keychain" 2>/dev/null |
        awk '/^SHA-1 hash:/ { print $3 }'
}
signer="$(find_signer)"
if [ -z "$signer" ]; then
    cat > "$private/openssl.cnf" <<'CONFIG'
[req]
prompt = no
distinguished_name = subject
x509_extensions = signing
[subject]
CN = MacPulse Local Signing
[signing]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
CONFIG
    /usr/bin/openssl req -new -newkey rsa:3072 -x509 -sha256 -nodes -days 3650 \
        -config "$private/openssl.cnf" -keyout "$private/key.pem" -out "$private/cert.pem" 2>"$private/openssl.log"
    /usr/bin/openssl rand -hex 24 | tr -d '\n' > "$private/passphrase"
    /usr/bin/openssl pkcs12 -export -name "$identity" -passout "file:$private/passphrase" -inkey "$private/key.pem" \
        -in "$private/cert.pem" -out "$private/identity.p12"
    "$private/keychain" "$keychain" import "$private/identity.p12" "$private/passphrase"
    signer="$(find_signer)"
fi
case "$signer" in
    ''|*[!0-9A-Fa-f]*) echo "Expected one $identity certificate in the login keychain." >&2; exit 1 ;;
esac
[ "${#signer}" -eq 40 ] || { echo "Invalid local signing identity fingerprint." >&2; exit 1; }
/usr/bin/security find-certificate -c "$identity" -p "$keychain" |
    /usr/bin/openssl x509 -outform der -out "$private/certificate.der"
subject="$(/usr/bin/openssl x509 -inform der -in "$private/certificate.der" -noout -subject -nameopt RFC2253 |
    sed 's/^subject=[[:space:]]*//')"
[ "$subject" = "CN=$identity" ] || { echo "Expected the exact local signing certificate." >&2; exit 1; }
"$private/keychain" "$keychain" check "$private/certificate.der"
/usr/bin/codesign --force --timestamp=none --keychain "$keychain" --sign "$signer" \
    --requirements "=designated => identifier \"app.macpulse.monitor\" and certificate leaf = H\"$signer\"" "$bundle"
/usr/bin/codesign --verify --strict "$bundle"
printf '%s\n' "$bundle"

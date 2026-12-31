#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT

# Generate a synthetic Root CA + IP-SAN Leaf certificate solely for offline unit tests.
mkdir -p "$t/cfg"
openssl genrsa -out "$t/ca.key" 2048 >/dev/null 2>&1
openssl req -x509 -new -nodes -key "$t/ca.key" -sha256 -days 365 \
    -subj "/CN=F50Pro Test CA" -out "$t/ca.crt" >/dev/null 2>&1
cat > "$t/leaf.ext" <<'EOF'
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=IP:192.0.2.1
EOF
openssl genrsa -out "$t/leaf.key" 2048 >/dev/null 2>&1
openssl req -new -key "$t/leaf.key" -subj "/CN=192.0.2.1" -out "$t/leaf.csr" >/dev/null 2>&1
openssl x509 -req -in "$t/leaf.csr" -CA "$t/ca.crt" -CAkey "$t/ca.key" -CAcreateserial \
    -out "$t/leaf.crt" -days 365 -sha256 -extfile "$t/leaf.ext" >/dev/null 2>&1
ROOT_PIN="$(openssl x509 -in "$t/ca.crt" -outform DER | shasum -a 256 | awk '{print tolower($1)}')"
LEAF_PIN="$(openssl x509 -in "$t/leaf.crt" -outform DER | shasum -a 256 | awk '{print tolower($1)}')"
cp "$t/ca.crt" "$t/cfg/management.crt"
cat > "$t/cfg/companion.json" <<EOF
{
  "host": "192.0.2.1",
  "ca_file": "management.crt",
  "root_pin": "$ROOT_PIN",
  "leaf_pin": "$LEAF_PIN"
}
EOF

swiftc -swift-version 5 -parse-as-library Model.swift Transport.swift notify-test.swift -o "$t/notify"
"$t/notify"
swiftc -swift-version 5 -parse-as-library Placement.swift placement-test.swift -o "$t/geometry"
"$t/geometry"
{ echo 'import AppKit'; sed -n '/^@MainActor enum BarArtwork/,/^}/p' App.swift; } > "$t/Bar.swift"
swiftc -swift-version 5 -parse-as-library "$t/Bar.swift" bar-test.swift -o "$t/bar"
"$t/bar"
swiftc -swift-version 5 -parse-as-library Transport.swift transport-test.swift -o "$t/transport"
"$t/transport" "$t/cfg" "$t/ca.crt" "$t/leaf.crt" "$@"
swiftc -swift-version 5 -parse-as-library Model.swift Transport.swift model-test.swift -o "$t/model"
"$t/model" "$@"
swiftc -swift-version 5 -parse-as-library Transport.swift ClashTun.swift clashtun-test.swift -o "$t/clashtun"
"$t/clashtun"
swiftc -swift-version 5 -parse-as-library Lifecycle.swift lifecycle-test.swift -o "$t/lifecycle"
"$t/lifecycle"

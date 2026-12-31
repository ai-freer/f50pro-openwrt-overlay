#!/bin/bash
set -euo pipefail

# Pair the macOS companion with your F50 Pro by saving its Root CA certificate
# and exact SHA-256 DER pins (Root + Leaf) into ~/.config/f50pro/.

HOST=""
SSH_USER="root"
CA_CERT=""
ASSUME_YES=0
CONFIG_DIR="${F50PRO_CONFIG_DIR:-$HOME/.config/f50pro}"

usage() {
    cat <<'EOF'
Usage: ./pair-device.sh [--host <ipv4>] [--user <ssh-user>] [--ca-cert <path>] [--yes]

Saves management.crt and companion.json under ~/.config/f50pro/ (or $F50PRO_CONFIG_DIR).
If --host is omitted, attempts to detect the connected F50 Pro OpenWrt USB gateway IPv4.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --host) HOST="${2:-}"; shift 2 ;;
        --user) SSH_USER="${2:-}"; shift 2 ;;
        --ca-cert) CA_CERT="${2:-}"; shift 2 ;;
        --yes) ASSUME_YES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

detect_usb_host() {
    python3 - <<'PY'
import ipaddress, re, subprocess
try:
    ioreg = subprocess.check_output(
        ["ioreg", "-r", "-n", "F50 Pro OpenWrt", "-l", "-w", "0"],
        text=True, stderr=subprocess.DEVNULL
    )
except Exception:
    raise SystemExit(1)
m = re.search(r'"BSD Name"\s*=\s*"([^"]+)"', ioreg)
if not m:
    raise SystemExit(1)
bsd = m.group(1)
try:
    info = subprocess.check_output(
        ["ipconfig", "getpacket", bsd],
        text=True, stderr=subprocess.DEVNULL
    )
    rm = re.search(r'router\s+\{([0-9.]+)', info)
    if rm:
        ipaddress.IPv4Address(rm.group(1))
        print(rm.group(1))
        raise SystemExit(0)
except Exception:
    pass
try:
    addr = subprocess.check_output(
        ["ipconfig", "getifaddr", bsd],
        text=True, stderr=subprocess.DEVNULL
    ).strip()
    parts = addr.split(".")
    if len(parts) == 4:
        cand = ".".join(parts[:3]) + ".1"
        ipaddress.IPv4Address(cand)
        print(cand)
        raise SystemExit(0)
except Exception:
    pass
raise SystemExit(1)
PY
}

if [ -z "$HOST" ]; then
    HOST="$(detect_usb_host || true)"
fi
if [ -z "$HOST" ]; then
    echo "ERROR: could not auto-detect F50 USB gateway; pass --host <ipv4>" >&2
    exit 1
fi
python3 - "$HOST" <<'PY'
import ipaddress, sys
ipaddress.IPv4Address(sys.argv[1])
PY

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

CHAIN_OUT="$TMP/chain.pem"
openssl s_client -showcerts -servername "$HOST" -connect "$HOST:443" </dev/null >"$TMP/s_client.out" 2>/dev/null || true
awk '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/' "$TMP/s_client.out" >"$CHAIN_OUT"

CERT_COUNT="$(grep -c 'BEGIN CERTIFICATE' "$CHAIN_OUT" || true)"
if [ "$CERT_COUNT" -lt 1 ]; then
    echo "ERROR: failed to read TLS certificate from https://$HOST:443" >&2
    exit 1
fi

awk '
    /-----BEGIN CERTIFICATE-----/ { n++; file = sprintf("'"$TMP"'/cert_%d.pem", n) }
    n > 0 { print > file }
    /-----END CERTIFICATE-----/ { close(file) }
' "$CHAIN_OUT"

LEAF_PEM="$TMP/cert_1.pem"
ROOT_PEM=""
if [ -n "$CA_CERT" ]; then
    [ -r "$CA_CERT" ] || { echo "ERROR: cannot read --ca-cert $CA_CERT" >&2; exit 1; }
    ROOT_PEM="$CA_CERT"
elif [ "$CERT_COUNT" -ge 2 ]; then
    ROOT_PEM="$TMP/cert_$CERT_COUNT.pem"
else
    echo "Server presented only 1 certificate; attempting to read /etc/uhttpd.crt via SSH ($SSH_USER@$HOST)..."
    ssh -o ConnectTimeout=5 "$SSH_USER@$HOST" 'cat /etc/uhttpd.crt' >"$TMP/ssh_ca.pem"
    if ! grep -q 'BEGIN CERTIFICATE' "$TMP/ssh_ca.pem"; then
        echo "ERROR: could not fetch Root CA; re-run with --ca-cert <path>" >&2
        exit 1
    fi
    ROOT_PEM="$TMP/ssh_ca.pem"
fi

LEAF_PIN="$(openssl x509 -in "$LEAF_PEM" -outform DER | shasum -a 256 | awk '{print tolower($1)}')"
ROOT_PIN="$(openssl x509 -in "$ROOT_PEM" -outform DER | shasum -a 256 | awk '{print tolower($1)}')"

echo "Pairing target: https://$HOST:443"
echo "  Root CA SHA-256: $ROOT_PIN"
echo "  Leaf    SHA-256: $LEAF_PIN"
openssl x509 -in "$LEAF_PEM" -noout -subject -dates -ext subjectAltName 2>/dev/null || true

if [ "$ASSUME_YES" != "1" ]; then
    printf "Save these certificate pins to %s? [y/N] " "$CONFIG_DIR"
    read -r ans
    case "$ans" in
        y|Y|yes|YES) ;;
        *) echo "Cancelled."; exit 1 ;;
    esac
fi

mkdir -p "$CONFIG_DIR"
chmod 700 "$CONFIG_DIR"
cp -f "$ROOT_PEM" "$CONFIG_DIR/management.crt.tmp"
chmod 644 "$CONFIG_DIR/management.crt.tmp"
mv -f "$CONFIG_DIR/management.crt.tmp" "$CONFIG_DIR/management.crt"

cat >"$CONFIG_DIR/companion.json.tmp" <<EOF
{
  "host": "$HOST",
  "ca_file": "management.crt",
  "root_pin": "$ROOT_PIN",
  "leaf_pin": "$LEAF_PIN"
}
EOF
chmod 600 "$CONFIG_DIR/companion.json.tmp"
mv -f "$CONFIG_DIR/companion.json.tmp" "$CONFIG_DIR/companion.json"
echo "Paired successfully: $CONFIG_DIR/companion.json"

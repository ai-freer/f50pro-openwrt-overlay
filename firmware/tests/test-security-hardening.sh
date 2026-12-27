#!/bin/sh
# Offline regression tests for f50pro-security-sync (default-guest + trusted-MAC whitelist)
set -eu

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-security-sync"
sh -n "$SCRIPT"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

MOCK_BIN="$TMP/bin"
STATE="$TMP/state"
INIT_DIR="$TMP/init.d"
GADGET_DIR="$TMP/gadget"
mkdir -p "$MOCK_BIN" "$STATE" "$INIT_DIR" "$GADGET_DIR/u30pro/functions/ncm.usb0"

# Allocate test-only addresses by role. The empty list reserves index zero.
fixture_mac() { printf '%02x:%02x:%02x:%02x:%02x:%02x' 2 0 0 0 0 "$1"; }
EMPTY_MAC="$(fixture_mac 0)"
GADGET_MAC="$(fixture_mac 1)"
USB_MAC="$(fixture_mac 2)"
BRIDGE_MAC="$(fixture_mac 3)"
OWNER_MAC="$(fixture_mac 4)"
FAMILY_MAC="$(fixture_mac 5)"
GUEST_MAC="$(fixture_mac 6)"
PERMANENT_MAC="$(fixture_mac 7)"
export BRIDGE_MAC PERMANENT_MAC

echo "$GADGET_MAC" > "$GADGET_DIR/u30pro/functions/ncm.usb0/host_addr"

cat > "$STATE/uci.kv" <<EOF
system.@system[0].log_size=128
system.@system[0].log_buffer_size=1024
uhttpd.main=uhttpd
uhttpd.main.redirect_https=0
uhttpd.main.listen_http=0.0.0.0:80
firewall.tailscale_zone=zone
firewall.tailscale_zone.input=ACCEPT
firewall.tailscale_zone.forward=REJECT
firewall.ts_mac_service_web=rule
firewall.ts_mac_service_web.dest_port=8000
firewall.ts_mac_service_web.src_mac=$USB_MAC
firewall.ts_mac_service_dns=rule
firewall.ts_mac_service_dns.src_mac=$USB_MAC
dhcp.mac_usb_ncm.mac=$USB_MAC
openclash.config.lan_ac_mode=0
openclash.config.lan_ac_black_macs=$EMPTY_MAC
EOF

: > "$STATE/openclash.conf"
: > "$STATE/actions.log"
: > "$STATE/nft.rules"

cat > "$MOCK_BIN/uci" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-q" ]; then shift; fi
cmd="${1:-}"; shift || true
kv="$MOCK_STATE/uci.kv"
case "$cmd" in
    show)
        [ "$1" = firewall ] && [ "${MOCK_SHOW_FAIL:-0}" = 0 ] || exit 1
        awk '/^firewall[.]/' "$kv" || exit 1
        ;;
    get)
        key="${1:-}"
        [ "${MOCK_GET_FAIL:-}" != "$key" ] || exit 1
        awk -F= -v k="$key" '$1==k {print $2; found=1; exit} END{exit (found?0:1)}' "$kv" || exit 1
        ;;
    set)
        pair="${1:-}"
        key="${pair%%=*}"
        [ "${MOCK_SET_FAIL:-}" != "$key" ] || exit 1
        awk -F= -v k="$key" '$1!=k' "$kv" > "$kv.tmp" && mv "$kv.tmp" "$kv"
        printf '%s\n' "$pair" >> "$kv"
        ;;
    delete)
        key="${1:-}"
        awk -F= -v k="$key" '$1!=k' "$kv" > "$kv.tmp" && mv "$kv.tmp" "$kv"
        ;;
    add_list)
        pair="${1:-}"
        key="${pair%%=*}"
        val="${pair#*=}"
        cur="$(awk -F= -v k="$key" '$1==k {print $2; exit}' "$kv")"
        awk -F= -v k="$key" '$1!=k' "$kv" > "$kv.tmp" && mv "$kv.tmp" "$kv"
        if [ -n "$cur" ]; then
            printf '%s=%s %s\n' "$key" "$cur" "$val" >> "$kv"
        else
            printf '%s=%s\n' "$key" "$val" >> "$kv"
        fi
        ;;
    commit)
        [ "${MOCK_COMMIT_FAIL:-}" != "$1" ] || exit 1
        printf 'uci commit %s\n' "${1:-}" >> "$MOCK_STATE/actions.log"
        ;;
esac
exit 0
EOF
chmod 755 "$MOCK_BIN/uci"

cat > "$MOCK_BIN/ps" <<'EOF'
#!/bin/sh
if [ -e "$MOCK_STATE/log.live" ] && [ "${STALE_LOG:-0}" = 0 ]; then
    echo " 1081 logd 1928 S /sbin/logd -S 1024"
else
    echo " 1081 logd 1928 S /sbin/logd -S 128"
fi
echo " 2048 grep      1200 S    grep -q /sbin/[l]ogd -S 1024"
EOF
chmod 755 "$MOCK_BIN/ps"

cat > "$MOCK_BIN/pidof" <<'EOF'
#!/bin/sh
[ "$1" = uhttpd ] && [ -e "$MOCK_STATE/uhttpd.live" ]
EOF
chmod 755 "$MOCK_BIN/pidof"

cat > "$MOCK_BIN/nft" <<'EOF'
#!/bin/sh
if [ "$1" = "-n" ]; then shift; fi
if [ "${1:-}" = "-f" ] && [ "${2:-}" = "-" ]; then
    [ "${MOCK_NFT_FAIL:-0}" != 1 ] || exit 1
    cat >> "$MOCK_STATE/nft.rules"
    exit 0
fi
if [ "$2" = set ]; then
    if [ "$5" = "lan_ac_white_macs" ]; then
        [ "${MOCK_OC_RUNNING:-0}" = "1" ] || exit 1
        grep '^add element' "$MOCK_STATE/nft.rules" | tail -1
    elif [ "${MOCK_STALE_SET:-}" != "$4" ]; then
        grep 'elements = ' "$MOCK_STATE/nft.rules" | tail -1
    fi
elif [ "$2" = table ] || [ "$3" = bridge ]; then
    [ "${MOCK_GUARD_ERROR:-0}" = 0 ] || exit 1
    cat "$MOCK_STATE/nft.rules"
elif [ "$2" = chain ]; then
    [ "${MOCK_CHAIN_ERROR:-0}" = 0 ] || exit 1
    for rule in 'tcp dport 8000' 'tcp dport 53' 'udp dport 53'; do
        [ "${MISSING_RULE:-}" != "$rule" ] || continue
        echo "$rule ether saddr { $(cat "$MOCK_STATE/active") } jump accept_to_tailscale"
    done
fi
exit 0
EOF
chmod 755 "$MOCK_BIN/nft"

cat > "$MOCK_BIN/bridge" <<'EOF'
#!/bin/sh
echo "$BRIDGE_MAC master br-lan"
echo "$PERMANENT_MAC master br-lan permanent"
EOF
chmod 755 "$MOCK_BIN/bridge"

cat > "$MOCK_BIN/logger" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$MOCK_BIN/logger"
printf '%s\n' '#!/bin/sh' 'exit 0' > "$MOCK_BIN/flock"
chmod 755 "$MOCK_BIN/flock"

cat > "$MOCK_BIN/curl" <<'EOF'
#!/bin/sh
for arg in "$@"; do :; done
if ! grep -q 'jump guest_forward' "$MOCK_STATE/nft.rules"; then
    echo 'early curl' >> "$MOCK_STATE/actions.log"
    exit 1
fi
echo "curl:$arg" >> "$MOCK_STATE/actions.log"
case "$arg" in 'http://127.0.0.1:80/'|'http://[::1]:8080/') ;; *) exit 1 ;; esac
echo "${REDIRECT_RESPONSE:-307 https://127.0.0.1/}"
EOF
chmod 755 "$MOCK_BIN/curl"
for svc in log uhttpd firewall openclash; do
    cat > "$INIT_DIR/$svc" <<EOF
#!/bin/sh
echo "init:$svc:\${1:-}" >> "\$MOCK_STATE/actions.log"
[ "\${SERVICE_FAIL:-}" != "$svc" ] || exit 1
touch "\$MOCK_STATE/$svc.live"
exit 0
EOF
    chmod 755 "$INIT_DIR/$svc"
done

cat > "$INIT_DIR/firewall" <<'EOF'
#!/bin/sh
echo "init:firewall:$1" >> "$MOCK_STATE/actions.log"
[ "${MOCK_RELOAD_ERROR:-0}" = 0 ] || exit 1
uci -q get firewall.ts_mac_service_web.src_mac > "$MOCK_STATE/active" ||
    uci -q get firewall.ts_mac_service_dns.src_mac > "$MOCK_STATE/active"
[ -s "$MOCK_STATE/active" ] || : > "$MOCK_STATE/active"
EOF

cat > "$TMP/devices.json" <<EOF
{
  "$OWNER_MAC": { "name": "MyDevice", "owner": "me" },
  "$FAMILY_MAC": { "name": "FamilyPad", "owner": "family" },
  "$GUEST_MAC": { "name": "GuestPhone", "owner": "guest" }
}
EOF

export PATH="$MOCK_BIN:$PATH"
export MOCK_STATE="$STATE"
export F50PRO_STATE_DIR="$STATE"
export F50PRO_DEVICES_FILE="$TMP/devices.json"
export F50PRO_INIT_DIR="$INIT_DIR"
export F50PRO_OC_CONFIG="$STATE/openclash.conf"
export F50PRO_GADGET_DIR="$GADGET_DIR"

# Test 1: --all converges logd 1024, redirect_https=1, tailscale input=REJECT, and trusted whitelist
sh "$SCRIPT" --all
grep -Fqx 'system.@system[0].log_size=1024' "$STATE/uci.kv"
grep -Fqx 'init:log:restart' "$STATE/actions.log"
grep -Fqx 'uhttpd.main.redirect_https=1' "$STATE/uci.kv"
grep -Fqx 'init:uhttpd:reload' "$STATE/actions.log"
grep -Fqx 'firewall.tailscale_zone.input=REJECT' "$STATE/uci.kv"
grep -Fqx 'firewall.ts_allow_ping.icmp_type=echo-request' "$STATE/uci.kv"
grep -Fqx 'init:firewall:reload' "$STATE/actions.log"
echo "PASS case 1: --all converges logd 1024, redirect_https=1, and tailscale input=REJECT"

# Test 2: trusted_macs includes sentinel + gadget/dhcp/bridge USB + me/family, EXCLUDES guest
WANT_REAL="$GADGET_MAC $USB_MAC $BRIDGE_MAC $OWNER_MAC $FAMILY_MAC"
WANT_ALL="$EMPTY_MAC $WANT_REAL"
grep -Fqx 'openclash.config.lan_ac_mode=1' "$STATE/uci.kv"
if grep -Fq 'openclash.config.lan_ac_black_macs=' "$STATE/uci.kv"; then exit 1; fi
grep -Fqx "openclash.config.lan_ac_white_macs=$WANT_ALL" "$STATE/uci.kv"
grep -Fqx "firewall.ts_mac_service_web.src_mac=$WANT_REAL" "$STATE/uci.kv"
grep -Fqx "firewall.ts_mac_service_dns.src_mac=$WANT_REAL" "$STATE/uci.kv"
grep -Fq 'set trusted_macs' "$STATE/nft.rules"
grep -Fq 'meta mark set 0x557362 accept' "$STATE/nft.rules"
grep -Fq "$OWNER_MAC" "$STATE/nft.rules"
grep -Fq "$FAMILY_MAC" "$STATE/nft.rules"
if grep -Fq "$GUEST_MAC" "$STATE/nft.rules"; then exit 1; fi
echo "PASS case 2: trusted_macs, OpenClash lan_ac_mode=1, USB mark, and Tailscale src_mac synced"

# Test 3: --devices-only updates live OpenClash whitelist nft set without restarting log/uhttpd
: > "$STATE/actions.log"
: > "$STATE/nft.rules"
echo '{}' > "$TMP/devices.json"
MOCK_OC_RUNNING=1 sh "$SCRIPT" --devices-only
if grep -Fq 'init:log:' "$STATE/actions.log"; then exit 1; fi
if grep -Fq 'init:uhttpd:' "$STATE/actions.log"; then exit 1; fi
grep -Fq 'flush set inet fw4 lan_ac_white_macs' "$STATE/nft.rules"
grep -Fq "add element inet fw4 lan_ac_white_macs { $EMPTY_MAC, $GADGET_MAC, $USB_MAC, $BRIDGE_MAC }" "$STATE/nft.rules"
echo "PASS case 3: --devices-only live-updates OpenClash whitelist nft set"

sh "$SCRIPT" --verify
if MISSING_RULE='udp dport 53' sh "$SCRIPT" --verify; then exit 1; fi
if MOCK_GUARD_ERROR=1 sh "$SCRIPT" --verify; then exit 1; fi
test ! -e "$STATE/f50pro-security.pending"
if MOCK_NFT_FAIL=1 sh "$SCRIPT" --devices-only; then exit 1; fi
test -f "$STATE/f50pro-security.pending"
for table in f50pro_guest_bridge f50pro_guest_guard; do
    if MOCK_STALE_SET="$table" sh "$SCRIPT" --devices-only; then exit 1; fi
done
echo "PASS case 4: nft failure and stale members cannot report success"
echo "$WANT_ALL" > "$STATE/active"
if MOCK_RELOAD_ERROR=1 sh "$SCRIPT" --rpc-locked; then exit 1; fi
test -f "$STATE/f50pro-security.pending"
sh "$SCRIPT" --rpc-locked
test ! -e "$STATE/f50pro-security.pending"
echo "PASS case 5: mismatched live forwarding rules, reload failure and retry"

# Commit can fail after get already reflects all staged values.
for pkg in openclash firewall; do
    case "$pkg" in
        openclash) uci set openclash.config.lan_ac_mode=0 ;;
        firewall) uci set firewall.ts_mac_service_dns.src_mac= ;;
    esac
    for mode in --devices-only --rpc-locked; do
        if MOCK_COMMIT_FAIL="$pkg" sh "$SCRIPT" "$mode"; then exit 1; fi
        test -e "$STATE/f50pro-security.pending.$pkg"
        if sh "$SCRIPT" --verify; then exit 1; fi
    done
    : > "$STATE/actions.log"
    sh "$SCRIPT" --devices-only
    grep -Fqx "uci commit $pkg" "$STATE/actions.log"
    test ! -e "$STATE/f50pro-security.pending.$pkg"
    sh "$SCRIPT" --verify
done
echo "PASS: consecutive staged whitelist commit failures and recovery"

: > "$STATE/nft.rules"
: > "$STATE/actions.log"
sh "$SCRIPT" --all
grep -q '^curl:' "$STATE/actions.log"
if grep -q 'early curl' "$STATE/actions.log"; then exit 1; fi
if MOCK_SHOW_FAIL=1 sh "$SCRIPT" --verify; then exit 1; fi
if MOCK_GET_FAIL=firewall.ts_mac_service_dns sh "$SCRIPT" --devices-only; then exit 1; fi
if MOCK_GET_FAIL=firewall.tailscale_zone sh "$SCRIPT" --all; then exit 1; fi
sh "$SCRIPT" --all
if MOCK_GET_FAIL=firewall.tailscale_zone sh "$SCRIPT" --verify; then exit 1; fi
echo "PASS: guest guards precede HTTP probe, firewall inventory errors fail closed"
: > "$STATE/actions.log"
if MOCK_CHAIN_ERROR=1 sh "$SCRIPT" --devices-only; then exit 1; fi
if grep -q 'init:firewall' "$STATE/actions.log"; then exit 1; fi
: > "$TMP/devices.json"
if sh "$SCRIPT" --devices-only; then exit 1; fi
test -f "$STATE/f50pro-security.pending"
echo "PASS case 6: read failure does not trigger blind reload or clear pending"
echo '{}' > "$TMP/devices.json"
for sec in web dns; do
    uci delete "firewall.ts_mac_service_$sec"
    uci delete "firewall.ts_mac_service_$sec.src_mac"
done
uci delete firewall.ts_mac_service_web.dest_port
export F50PRO_OC_CONFIG="$STATE/not-installed"
sh "$SCRIPT" --devices-only
sh "$SCRIPT" --verify
MOCK_CHAIN_ERROR=1 sh "$SCRIPT" --verify
echo "PASS case 7: no optional service or proxy"


# DNS-only deployments must sync and read both live protocols without a web rule.
uci set firewall.ts_mac_service_dns=rule
uci set "firewall.ts_mac_service_dns.src_mac=$OWNER_MAC"
if sh "$SCRIPT" --verify; then exit 1; fi
sh "$SCRIPT" --devices-only
sh "$SCRIPT" --verify
if grep -Fq "$OWNER_MAC" "$STATE/active"; then exit 1; fi
echo "$OWNER_MAC" > "$STATE/active"
if sh "$SCRIPT" --verify; then exit 1; fi
if MOCK_RELOAD_ERROR=1 sh "$SCRIPT" --rpc-locked; then exit 1; fi
sh "$SCRIPT" --rpc-locked
if grep -q '^firewall.ts_mac_service_web' "$STATE/uci.kv"; then exit 1; fi
if MISSING_RULE='udp dport 53' sh "$SCRIPT" --verify; then exit 1; fi
if MISSING_RULE='tcp dport 53' sh "$SCRIPT" --verify; then exit 1; fi
MISSING_RULE='tcp dport 8000' sh "$SCRIPT" --verify
if MOCK_GET_FAIL=firewall.ts_mac_service_dns MISSING_RULE='udp dport 53' sh "$SCRIPT" --verify; then exit 1; fi
if MOCK_GET_FAIL=firewall.ts_mac_service_dns sh "$SCRIPT" --devices-only; then exit 1; fi
sh "$SCRIPT" --devices-only
echo "PASS: optional DNS-only service convergence + live rollback detection"

uci delete firewall.ts_mac_service_dns
uci delete firewall.ts_mac_service_dns.src_mac
uci set firewall.ts_mac_service_web=rule
uci set firewall.ts_mac_service_web.dest_port=8000
uci set "firewall.ts_mac_service_web.src_mac=$OWNER_MAC"
sh "$SCRIPT" --devices-only
MISSING_RULE='udp dport 53' sh "$SCRIPT" --verify
if MOCK_GET_FAIL=firewall.ts_mac_service_web sh "$SCRIPT" --verify; then exit 1; fi
if MISSING_RULE='tcp dport 8000' sh "$SCRIPT" --verify; then exit 1; fi
if grep -q '^firewall.ts_mac_service_dns' "$STATE/uci.kv"; then exit 1; fi
uci set firewall.ts_mac_service_web.dest_port=65536
if sh "$SCRIPT" --verify; then exit 1; fi
uci set firewall.ts_mac_service_web.dest_port=8000
echo "PASS: optional web-only service convergence and port checks"
# A committed option or successful init command alone is not a live check.
echo '{}' > "$TMP/devices.json"
for svc in log uhttpd; do
    rm -f "$STATE/$svc.live"
    if SERVICE_FAIL="$svc" sh "$SCRIPT" --all; then exit 1; fi
    test -f "$STATE/f50pro-services.pending"
    for mode in --devices-only --rpc-locked; do
        sh "$SCRIPT" "$mode"
        test ! -e "$STATE/f50pro-security.pending"
        test -f "$STATE/f50pro-services.pending"
    done
    if sh "$SCRIPT" --verify; then exit 1; fi
    sh "$SCRIPT" --all
    test ! -e "$STATE/f50pro-services.pending"
    sh "$SCRIPT" --verify
done
if STALE_LOG=1 sh "$SCRIPT" --all; then exit 1; fi
if REDIRECT_RESPONSE='200 ' sh "$SCRIPT" --verify; then exit 1; fi
if REDIRECT_RESPONSE='302 http://127.0.0.1/' sh "$SCRIPT" --all; then exit 1; fi
sh "$SCRIPT" --all
test ! -e "$STATE/f50pro-security.pending"
echo "PASS: logd and uhttpd errors, stale process, live redirect and retry"

# Require an actual local redirect on each configured listener.
: > "$STATE/actions.log"
uci set 'uhttpd.main.listen_http=[::]:8080'
sh "$SCRIPT" --all
grep -Fqx 'curl:http://[::1]:8080/' "$STATE/actions.log"
if grep -q '^init:uhttpd:' "$STATE/actions.log"; then exit 1; fi
uci set 'uhttpd.main.listen_http=80 [::1]:8080'
sh "$SCRIPT" --verify
uci set 'uhttpd.main.listen_http=80 [::1]:8081'
if sh "$SCRIPT" --verify; then exit 1; fi
: > "$STATE/actions.log"
for invalid in '' '192.0.2.1:80' '127.0.0.1:0' '65536' '0.0.0.0:80:80'; do
    uci set "uhttpd.main.listen_http=$invalid"
    if sh "$SCRIPT" --verify; then exit 1; fi
done
if sh "$SCRIPT" --all; then exit 1; fi
uci set 'uhttpd.main.listen_http=0.0.0.0:80'
if MOCK_GET_FAIL=uhttpd.main.listen_http sh "$SCRIPT" --all; then exit 1; fi
if grep -Eq '^(curl:|init:uhttpd:)' "$STATE/actions.log"; then exit 1; fi
sh "$SCRIPT" --all
if MOCK_GET_FAIL=uhttpd.main sh "$SCRIPT" --verify; then exit 1; fi
echo "PASS: IPv6 redirect, unsupported and unreadable HTTP listeners"

# System configuration errors must not block guest guards on cold boot.
: > "$STATE/nft.rules"
uci set 'system.@system[0].log_size=128'
if MOCK_SET_FAIL='system.@system[0].log_size' sh "$SCRIPT" --all; then exit 1; fi
grep -Fq 'jump guest_forward' "$STATE/nft.rules"
test ! -e "$STATE/f50pro-security.pending"
test -e "$STATE/f50pro-services.pending"
sh "$SCRIPT" --all
uci set uhttpd.main.redirect_https=0
if MOCK_COMMIT_FAIL=uhttpd sh "$SCRIPT" --all; then exit 1; fi
: > "$STATE/actions.log"
sh "$SCRIPT" --all
grep -Fqx 'uci commit uhttpd' "$STATE/actions.log"
uci set firewall.tailscale_zone.input=ACCEPT
if MOCK_RELOAD_ERROR=1 sh "$SCRIPT" --all; then exit 1; fi
test -e "$STATE/f50pro-zone.pending"
sh "$SCRIPT" --all
test ! -e "$STATE/f50pro-zone.pending"
sh "$SCRIPT" --verify
echo "PASS: service configuration and zone reload failures preserve guest policy"

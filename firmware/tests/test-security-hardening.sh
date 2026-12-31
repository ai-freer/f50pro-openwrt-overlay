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
firewall.tailscale_zone=zone
firewall.tailscale_zone.input=ACCEPT
firewall.tailscale_zone.forward=REJECT
firewall.ts_mac_service_web=rule
firewall.ts_mac_service_web.dest_port=8000
firewall.ts_mac_service_web.src_mac=$USB_MAC
firewall.ts_mac_service_dns=rule
firewall.ts_mac_service_dns.src_mac=$USB_MAC
dhcp.mac_usb_ncm.mac=$USB_MAC
dhcp.@dnsmasq[0]=dnsmasq
dhcp.@dnsmasq[0].rebind_domain=arpa
openclash.config.lan_ac_mode=0
openclash.config.lan_ac_black_macs=$EMPTY_MAC
EOF

: > "$STATE/openclash.conf"
: > "$STATE/actions.log"
: > "$STATE/nft.rules"
: > "$STATE/dnsmasq.conf"

cat > "$MOCK_BIN/uci" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-q" ]; then shift; fi
cmd="${1:-}"; shift || true
kv="$MOCK_STATE/uci.kv"
case "$cmd" in
    get)
        key="${1:-}"
        awk -F= -v k="$key" '$1==k {print $2; found=1; exit} END{exit (found?0:1)}' "$kv"
        ;;
    show)
        prefix="${1:-}"
        if [ -n "$prefix" ]; then
            grep -E "^${prefix}\." "$kv" || true
        else
            cat "$kv"
        fi
        ;;
    set)
        pair="${1:-}"
        key="${pair%%=*}"
        awk -F= -v k="$key" '$1!=k' "$kv" > "$kv.tmp" && mv "$kv.tmp" "$kv"
        printf '%s\n' "$pair" >> "$kv"
        ;;
    delete)
        key="${1:-}"
        awk -F= -v k="$key" '$1!=k && substr($1,1,length(k)+1)!=(k ".")' "$kv" > "$kv.tmp" && mv "$kv.tmp" "$kv"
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
        printf 'uci commit %s\n' "${1:-}" >> "$MOCK_STATE/actions.log"
        ;;
esac
exit 0
EOF
chmod 755 "$MOCK_BIN/uci"

cat > "$MOCK_BIN/ps" <<'EOF'
#!/bin/sh
echo " 1081 logd      1928 S    /sbin/logd -S 128"
echo " 2048 grep      1200 S    grep -q /sbin/[l]ogd -S 1024"
EOF
chmod 755 "$MOCK_BIN/ps"

cat > "$MOCK_BIN/pidof" <<'EOF'
#!/bin/sh
exit 1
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
    active_macs="$(cat "$MOCK_STATE/active")"
    active_kv="$MOCK_STATE/active.uci.kv"
    [ -f "$active_kv" ] || active_kv="$MOCK_STATE/uci.kv"
    for sec in $(sed -n 's/^firewall\.\(ts_mac_[A-Za-z0-9_]*\)=rule$/\1/p' "$active_kv" | sort -u); do
        dport="$(awk -F= -v k="firewall.${sec}.dest_port" '$1==k {print $2; exit}' "$active_kv")"
        dproto="$(awk -F= -v k="firewall.${sec}.proto" '$1==k {print $2; exit}' "$active_kv")"
        if [ -z "$dport" ]; then
            case "$sec" in
                *_dns) dport="53"; [ -n "$dproto" ] || dproto="tcp udp" ;;
                *) continue ;;
            esac
        fi
        [ -n "$dproto" ] || dproto="tcp"
        for p in $dproto; do
            for port in $dport; do
                echo "$p dport $port ether saddr { $active_macs } jump accept_to_tailscale"
            done
        done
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

for svc in log uhttpd firewall openclash dnsmasq; do
    cat > "$INIT_DIR/$svc" <<EOF
#!/bin/sh
echo "init:$svc:\${1:-}" >> "\$MOCK_STATE/actions.log"
exit 0
EOF
    chmod 755 "$INIT_DIR/$svc"
done

cat > "$INIT_DIR/firewall" <<'EOF'
#!/bin/sh
echo "init:firewall:$1" >> "$MOCK_STATE/actions.log"
[ "${MOCK_RELOAD_ERROR:-0}" = 0 ] || exit 1
cp "$MOCK_STATE/uci.kv" "$MOCK_STATE/active.uci.kv"
uci -q get firewall.ts_mac_service_web.src_mac > "$MOCK_STATE/active"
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
export F50PRO_DNSMASQ_CONF="$STATE/dnsmasq.conf"
export F50PRO_DNSMASQ_VAR_DIR="$TMP/no_var_etc"
export F50PRO_TS_SERVICES_FILE="$TMP/tailscale-services.json"
export F50PRO_MAGIC_DNS_SUFFIX=""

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
! grep -Fq 'openclash.config.lan_ac_black_macs=' "$STATE/uci.kv"
grep -Fqx "openclash.config.lan_ac_white_macs=$WANT_ALL" "$STATE/uci.kv"
grep -Fqx "firewall.ts_mac_service_web.src_mac=$WANT_REAL" "$STATE/uci.kv"
grep -Fqx "firewall.ts_mac_service_dns.src_mac=$WANT_REAL" "$STATE/uci.kv"
grep -Fq 'set trusted_macs' "$STATE/nft.rules"
grep -Fq 'meta mark set 0x557362 accept' "$STATE/nft.rules"
grep -Fq "$OWNER_MAC" "$STATE/nft.rules"
grep -Fq "$FAMILY_MAC" "$STATE/nft.rules"
! grep -Fq "$GUEST_MAC" "$STATE/nft.rules"
echo "PASS case 2: trusted_macs, OpenClash lan_ac_mode=1, USB mark, and Tailscale src_mac synced"

# Test 3: --devices-only updates live OpenClash whitelist nft set without restarting log/uhttpd
: > "$STATE/actions.log"
: > "$STATE/nft.rules"
echo '{}' > "$TMP/devices.json"
MOCK_OC_RUNNING=1 sh "$SCRIPT" --devices-only
! grep -Fq 'init:log:' "$STATE/actions.log"
! grep -Fq 'init:uhttpd:' "$STATE/actions.log"
grep -Fq 'flush set inet fw4 lan_ac_white_macs' "$STATE/nft.rules"
grep -Fq "add element inet fw4 lan_ac_white_macs { $EMPTY_MAC, $GADGET_MAC, $USB_MAC, $BRIDGE_MAC }" "$STATE/nft.rules"
echo "PASS case 3: --devices-only live-updates OpenClash whitelist nft set"

sh "$SCRIPT" --verify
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
: > "$STATE/actions.log"
if MOCK_CHAIN_ERROR=1 sh "$SCRIPT" --devices-only; then exit 1; fi
if grep -q 'init:firewall' "$STATE/actions.log"; then exit 1; fi
: > "$TMP/devices.json"
if sh "$SCRIPT" --devices-only; then exit 1; fi
test -f "$STATE/f50pro-security.pending"
echo "PASS case 6: read failure does not trigger blind reload or clear pending"
echo '{}' > "$TMP/devices.json"
uci delete firewall.ts_mac_service_web
uci delete firewall.ts_mac_service_dns
export F50PRO_OC_CONFIG="$STATE/not-installed"
sh "$SCRIPT" --devices-only
sh "$SCRIPT" --verify
echo "PASS case 7: no optional service or proxy"

# Test 8: dynamic MagicDNS forwarding + rebind_domain + tailscale-services.json convergence
cat > "$TMP/devices.json" <<EOF
{
  "$OWNER_MAC": { "name": "MyDevice", "owner": "me" }
}
EOF
cat > "$TMP/tailscale-services.json" <<'EOF'
{
  "services": [
    {
      "id": "demo_wiki",
      "name": "Allow-TS-Demo-Wiki",
      "dest_ip": "100.64.10.20",
      "dest_port": "8743",
      "proto": ["tcp"]
    },
    {
      "id": "demo_extra",
      "name": "Allow-TS-Demo-Extra",
      "dest_ip": "100.64.10.21",
      "dest_port": "9443",
      "proto": ["tcp"]
    }
  ]
}
EOF
: > "$STATE/actions.log"
cat > "$INIT_DIR/firewall" <<'EOF'
#!/bin/sh
echo "init:firewall:$1" >> "$MOCK_STATE/actions.log"
[ "${MOCK_RELOAD_ERROR:-0}" = 0 ] || exit 1
cp "$MOCK_STATE/uci.kv" "$MOCK_STATE/active.uci.kv"
awk -F= '/^firewall\.ts_mac_[A-Za-z0-9_]+\.src_mac=/ {print $2; exit}' "$MOCK_STATE/uci.kv" > "$MOCK_STATE/active"
EOF
F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --all
grep -Fqx 'server=/example-net.invalid/100.100.100.100@tailscale0' "$STATE/dnsmasq.conf"
grep -Fqx 'dhcp.@dnsmasq[0].rebind_domain=arpa example-net.invalid' "$STATE/uci.kv"
grep -Fqx 'init:dnsmasq:reload' "$STATE/actions.log"
grep -Fqx 'firewall.ts_mac_demo_wiki=rule' "$STATE/uci.kv"
grep -Fqx 'firewall.ts_mac_demo_wiki.f50app_managed=1' "$STATE/uci.kv"
grep -Fqx 'firewall.ts_mac_demo_wiki.dest_ip=100.64.10.20' "$STATE/uci.kv"
grep -Fqx 'firewall.ts_mac_demo_wiki.dest_port=8743' "$STATE/uci.kv"
grep -Fqx "firewall.ts_mac_demo_wiki.src_mac=$GADGET_MAC $USB_MAC $BRIDGE_MAC $OWNER_MAC" "$STATE/uci.kv"
grep -Fqx 'firewall.ts_mac_demo_extra.f50app_managed=1' "$STATE/uci.kv"
F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --verify
# Verify idempotency: second run does not duplicate server line or rebind domain
: > "$STATE/actions.log"
F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --all
[ "$(grep -Fc 'server=/example-net.invalid/100.100.100.100@tailscale0' "$STATE/dnsmasq.conf")" -eq 1 ]
! grep -Fq 'init:dnsmasq:' "$STATE/actions.log"
# Add an unmanaged manual rule and ensure revocation leaves it untouched
uci set firewall.ts_mac_manual_keep=rule
uci set firewall.ts_mac_manual_keep.dest_port=7443
uci set firewall.ts_mac_manual_keep.proto=tcp
uci set "firewall.ts_mac_manual_keep.src_mac=$GADGET_MAC $USB_MAC $BRIDGE_MAC $OWNER_MAC"
# Revoke demo_extra: --verify must fail until --all prunes it and reloads firewall
cat > "$TMP/tailscale-services.json" <<'EOF'
{
  "services": [
    {
      "id": "demo_wiki",
      "name": "Allow-TS-Demo-Wiki",
      "dest_ip": "100.64.10.20",
      "dest_port": "8743",
      "proto": ["tcp"]
    }
  ]
}
EOF
if F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --verify; then exit 1; fi
F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --all
! grep -Fq 'firewall.ts_mac_demo_extra' "$STATE/uci.kv"
! grep -Fq 'firewall.ts_mac_demo_extra' "$STATE/active.uci.kv"
grep -Fqx 'firewall.ts_mac_manual_keep=rule' "$STATE/uci.kv"
F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --verify
# Port change + failed firewall reload must self-heal on next --all convergence
cat > "$TMP/tailscale-services.json" <<'EOF'
{
  "services": [
    {
      "id": "demo_wiki",
      "name": "Allow-TS-Demo-Wiki",
      "dest_ip": "100.64.10.20",
      "dest_port": "8744",
      "proto": ["tcp"]
    }
  ]
}
EOF
if MOCK_RELOAD_ERROR=1 F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --all; then exit 1; fi
grep -Fqx 'firewall.ts_mac_demo_wiki.dest_port=8744' "$STATE/uci.kv"
grep -Fqx 'firewall.ts_mac_demo_wiki.dest_port=8743' "$STATE/active.uci.kv"
if F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --verify; then exit 1; fi
: > "$STATE/actions.log"
F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --all
grep -Fqx 'init:firewall:reload' "$STATE/actions.log"
grep -Fqx 'firewall.ts_mac_demo_wiki.dest_port=8744' "$STATE/active.uci.kv"
F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --verify
# Empty services array prunes remaining managed rule while keeping manual rule
printf '{"services":[]}\n' > "$TMP/tailscale-services.json"
if F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --verify; then exit 1; fi
F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --all
! grep -Fq 'firewall.ts_mac_demo_wiki' "$STATE/uci.kv"
grep -Fqx 'firewall.ts_mac_manual_keep=rule' "$STATE/uci.kv"
F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --verify
# Corrupt JSON fails closed on both --all and --verify
printf '{broken\n' > "$TMP/tailscale-services.json"
if F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --all; then exit 1; fi
if F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --verify; then exit 1; fi
echo "PASS case 8: MagicDNS, managed service revocation, manual rule preservation, and corrupt JSON fail-closed"

# Test 9: cold-boot DHCPv4 race fix (dhcp.lan.force=1, stale temp cleanup, reload->restart fallback)
printf '{"services":[]}\n' > "$TMP/tailscale-services.json"
mkdir -p "$STATE/var_etc"
export F50PRO_DNSMASQ_VAR_DIR="$STATE/var_etc"
cat >> "$STATE/uci.kv" <<'EOF'
dhcp.lan=dhcp
dhcp.lan.dhcpv4=server
EOF
printf '# truncated without dhcp-range\n' > "$STATE/var_etc/dnsmasq.conf.cfg01411c"
printf '# orphaned dead pid temp\n' > "$STATE/var_etc/dnsmasq.conf.cfg01411c.999999"
printf '# live pid temp\n' > "$STATE/var_etc/dnsmasq.conf.cfg01411c.$$"
cat > "$INIT_DIR/dnsmasq" <<'EOF'
#!/bin/sh
echo "init:dnsmasq:${1:-}" >> "$MOCK_STATE/actions.log"
if [ "${1:-}" = "reload" ] && [ "${MOCK_DNSMASQ_RELOAD_STALE:-0}" = "1" ]; then
    exit 0
fi
printf 'dhcp-range=set:lan,192.0.2.100,192.0.2.249,255.255.255.0,12h\n' > "$F50PRO_DNSMASQ_VAR_DIR/dnsmasq.conf.cfg01411c"
exit 0
EOF
chmod 755 "$INIT_DIR/dnsmasq"
if F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --verify; then exit 1; fi
: > "$STATE/actions.log"
MOCK_DNSMASQ_RELOAD_STALE=1 F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --all
grep -Fqx 'dhcp.lan.force=1' "$STATE/uci.kv"
test ! -e "$STATE/var_etc/dnsmasq.conf.cfg01411c.999999"
test -f "$STATE/var_etc/dnsmasq.conf.cfg01411c.$$"
rm -f "$STATE/var_etc/dnsmasq.conf.cfg01411c.$$"
grep -Fqx 'init:dnsmasq:reload' "$STATE/actions.log"
grep -Fqx 'init:dnsmasq:restart' "$STATE/actions.log"
grep -Eq '^dhcp-range=' "$STATE/var_etc/dnsmasq.conf.cfg01411c"
F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --verify
# Verify idempotency: second run does not reload/restart dnsmasq
: > "$STATE/actions.log"
F50PRO_MAGIC_DNS_SUFFIX="example-net.invalid" sh "$SCRIPT" --all
! grep -Fq 'init:dnsmasq:' "$STATE/actions.log"
echo "PASS case 9: cold-boot DHCPv4 race fix, stale temp cleanup, reload->restart fallback, and idempotency"
echo "ALL SECURITY HARDENING TESTS PASSED (9/9)"

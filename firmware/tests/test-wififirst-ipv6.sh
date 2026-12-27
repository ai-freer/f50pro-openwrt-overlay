#!/bin/sh
# Offline regression tests for wifi_first IPv4/IPv6 split-brain guard & hotplug failover
set -eu

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DISPATCH_SRC="$ROOT/firmware/etc/f50pro-local/files/usr/libexec/f50pro-key-dispatch.sh"
HOTPLUG_SRC="$ROOT/firmware/etc/f50pro-local/files/etc/hotplug.d/iface/97-f50pro-data-mode"
APPLY_SRC="$ROOT/firmware/etc/f50pro-local/apply.sh"

# Syntax checks first
sh -n "$DISPATCH_SRC"
sh -n "$HOTPLUG_SRC"
sh -n "$APPLY_SRC"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

MOCK_BIN="$TMP/bin"
STATE="$TMP/state"
SYSFS="$TMP/sysfs/ipv6/conf"
mkdir -p "$MOCK_BIN" "$STATE" "$SYSFS/sipa_eth0" "$TMP/run"
echo 1 > "$SYSFS/sipa_eth0/accept_ra_defrtr"

# Prepare isolated test copy of f50pro-key-dispatch.sh (only prepending MOCK_BIN and honoring F50PRO_LOCK_FILE on macOS)
DISPATCH="$TMP/f50pro-key-dispatch.sh"
sed \
  -e "s|^export PATH=.*|export PATH=\"$MOCK_BIN:\$PATH\"|" \
  -e 's|^LOCK_FILE="/run/f50pro-key-action.lock"|LOCK_FILE="${F50PRO_LOCK_FILE:-/run/f50pro-key-action.lock}"|' \
  "$DISPATCH_SRC" > "$DISPATCH"
chmod 755 "$DISPATCH"

# Mock flock (macOS lacks flock)
cat > "$MOCK_BIN/flock" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$MOCK_BIN/flock"

# Mock logger
cat > "$MOCK_BIN/logger" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_STATE/logger.log"
exit 0
EOF
chmod 755 "$MOCK_BIN/logger"

# Mock uci
cat > "$MOCK_BIN/uci" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-q" ]; then shift; fi
[ "${1:-}" = "get" ] || exit 0
key="${2:-}"
awk -F= -v k="$key" '$1==k {print $2; found=1; exit} END{exit (found?0:1)}' "$MOCK_STATE/uci.kv"
EOF
chmod 755 "$MOCK_BIN/uci"

# Mock ip
cat > "$MOCK_BIN/ip" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-o" ] && [ "${2:-}" = "link" ] && [ "${3:-}" = "show" ]; then
    echo "1: lo: <LOOPBACK,UP,LOWER_UP>"
    echo "5: sipa_eth0@NONE: <POINTOPOINT,MULTICAST,NOARP,UP,LOWER_UP>"
    echo "8: phy0-sta0: <BROADCAST,MULTICAST,UP,LOWER_UP>"
    exit 0
fi
fam="$1"; shift
if [ "${1:-}" = "route" ] && [ "${2:-}" = "show" ] && [ "${3:-}" = "default" ] && [ "${4:-}" = "dev" ]; then
    dev="$5"
    f="$MOCK_STATE/route_${fam}_${dev}"
    [ -s "$f" ] && cat "$f"
    exit 0
fi
if [ "${1:-}" = "route" ] && [ "${2:-}" = "flush" ] && [ "${3:-}" = "default" ] && [ "${4:-}" = "dev" ]; then
    dev="$5"
    printf 'flush %s %s\n' "$fam" "$dev" >> "$MOCK_STATE/ip_flush.log"
    rm -f "$MOCK_STATE/route_${fam}_${dev}"
    exit 0
fi
exit 0
EOF
chmod 755 "$MOCK_BIN/ip"

# Mock nft
cat > "$MOCK_BIN/nft" <<'EOF'
#!/bin/sh
case "${1:-} ${2:-} ${3:-} ${4:-}" in
    "list table inet f50pro_uplink_guard")
        if [ -s "$MOCK_STATE/nft.rules" ]; then
            cat "$MOCK_STATE/nft.rules"
            exit 0
        fi
        exit 1
        ;;
    "delete table inet f50pro_uplink_guard")
        rm -f "$MOCK_STATE/nft.rules"
        exit 0
        ;;
esac
if [ "${1:-}" = "-f" ] && [ "${2:-}" = "-" ]; then
    cat > "$MOCK_STATE/nft.rules"
    exit 0
fi
exit 0
EOF
chmod 755 "$MOCK_BIN/nft"

# Mock RS helper
cat > "$MOCK_BIN/rs-helper" <<'EOF'
#!/bin/sh
printf '%s\n' "$1" >> "$MOCK_STATE/rs.log"
exit 0
EOF
chmod 755 "$MOCK_BIN/rs-helper"

# Mock ubus (used by 97-f50pro-data-mode wwan gw cache)
cat > "$MOCK_BIN/ubus" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod 755 "$MOCK_BIN/ubus"

export PATH="$MOCK_BIN:$PATH"
export MOCK_STATE="$STATE"
export F50PRO_KEY_DISPATCH="$DISPATCH"
export F50PRO_MODE_FILE="$TMP/etc-f50pro-data-mode"
export F50PRO_ROUTE_LOCK_FILE="$TMP/run/uplink-route.lock"
export F50PRO_LOCK_FILE="$TMP/run/key-action.lock"
export F50PRO_SYSFS_IPV6_CONF_DIR="$SYSFS"
export F50PRO_RS_HELPER="$MOCK_BIN/rs-helper"
export F50PRO_NO_ASYNC_RS=1

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

reset_dual_wifi_first() {
    rm -f "$F50PRO_MODE_FILE" "$STATE/nft.rules" "$STATE/ip_flush.log" "$STATE/rs.log" "$STATE/logger.log"
    cat > "$STATE/uci.kv" <<'EOF'
wireless.wwan_sta.network=wwan
network.wan.disabled=0
network.wan.auto=1
network.wwan.defaultroute=1
network.wan.metric=50
network.wwan.metric=10
f50pro_keys.main.led_feedback=0
EOF
    echo 1 > "$SYSFS/sipa_eth0/accept_ra_defrtr"
    echo "default via 192.0.2.1 dev phy0-sta0 proto static metric 10" > "$STATE/route_-4_phy0-sta0"
    rm -f "$STATE/route_-6_phy0-sta0"
    echo "default dev sipa_eth0 proto static scope link metric 50" > "$STATE/route_-4_sipa_eth0"
    echo "default via fe80::1 dev sipa_eth0 proto ra metric 1024" > "$STATE/route_-6_sipa_eth0"
}

# Case 1: wifi_first + phy0-sta0 has IPv4 default route -> suppress sipa_eth0 IPv6, KEEP sipa_eth0 IPv4 metric 50
reset_dual_wifi_first
ACTION=ifup INTERFACE=wwan sh "$HOTPLUG_SRC"
[ "$(cat "$SYSFS/sipa_eth0/accept_ra_defrtr")" = "0" ] || fail "case1: expected accept_ra_defrtr=0"
[ ! -s "$STATE/route_-6_sipa_eth0" ] || fail "case1: expected sipa_eth0 IPv6 default route removed"
[ -s "$STATE/route_-4_sipa_eth0" ] || fail "case1: expected sipa_eth0 IPv4 default route KEPT for metric-50 failover"
grep -q 'icmpv6 type no-route' "$STATE/nft.rules" || fail "case1: expected wifi_first_v6_standby nft rule"
echo "PASS case 1: wifi_first + Wi-Fi UP suppresses cellular IPv6 and keeps IPv4 metric-50 failover"

# Case 2: wifi_first + wwan6 ifdown (IPv4 wwan still live) -> stays suppressed, no RS sent
ACTION=ifdown INTERFACE=wwan6 sh "$HOTPLUG_SRC"
[ "$(cat "$SYSFS/sipa_eth0/accept_ra_defrtr")" = "0" ] || fail "case2: wwan6 ifdown should keep accept_ra_defrtr=0"
grep -q 'icmpv6 type no-route' "$STATE/nft.rules" || fail "case2: wwan6 ifdown should keep standby guard"
[ ! -s "$STATE/rs.log" ] || fail "case2: wwan6 ifdown must not solicit RS"
echo "PASS case 2: wifi_first + wwan6 ifdown keeps standby cellular IPv6 suppressed"

# Case 3: wifi_first + wwan ifdown (Wi-Fi disconnected) -> clears guard, accept_ra_defrtr=1, triggers RS
ACTION=ifdown INTERFACE=wwan sh "$HOTPLUG_SRC"
[ "$(cat "$SYSFS/sipa_eth0/accept_ra_defrtr")" = "1" ] || fail "case3: wwan ifdown must restore accept_ra_defrtr=1"
[ ! -s "$STATE/nft.rules" ] || fail "case3: wwan ifdown must clear uplink guard table"
grep -q '^sipa_eth0$' "$STATE/rs.log" || fail "case3: wwan ifdown must send RS on sipa_eth0"
echo "PASS case 3: wifi_first + wwan ifdown clears guard, restores accept_ra_defrtr=1, and triggers RS"

# Case 4: cell_first even with Wi-Fi default route live -> clears guard and keeps accept_ra_defrtr=1
reset_dual_wifi_first
cat > "$STATE/uci.kv" <<'EOF'
wireless.wwan_sta.network=wwan
network.wan.disabled=0
network.wan.auto=1
network.wwan.defaultroute=1
network.wan.metric=10
network.wwan.metric=40
f50pro_keys.main.led_feedback=0
EOF
printf 'table inet f50pro_uplink_guard { }\n' > "$STATE/nft.rules"
echo 0 > "$SYSFS/sipa_eth0/accept_ra_defrtr"
rm -f "$STATE/route_-6_sipa_eth0"
"$DISPATCH" reconcile-dual-ipv6 "" ""
[ "$(cat "$SYSFS/sipa_eth0/accept_ra_defrtr")" = "1" ] || fail "case4: cell_first must keep accept_ra_defrtr=1"
[ ! -s "$STATE/nft.rules" ] || fail "case4: cell_first must clear uplink guard table"
grep -q '^sipa_eth0$' "$STATE/rs.log" || fail "case4: cell_first missing v6 default should solicit RS"
echo "PASS case 4: cell_first clears guard, keeps accept_ra_defrtr=1, and restores missing v6 default"

# Case 5: transition from wifi_first_v6_standby to wifi_only -> ensure_uplink_guard_state upgrades table
reset_dual_wifi_first
"$DISPATCH" reconcile-dual-ipv6 "" ""
grep -q 'icmpv6 type no-route' "$STATE/nft.rules" || fail "case5 setup: missing standby rule"
echo "wifi_only" > "$F50PRO_MODE_FILE"
# Extract and execute ensure_uplink_guard_state in isolation against the real script definitions
WRAP="$TMP/run-guard-check.sh"
sed '$d' "$DISPATCH" | sed '/^cmd=/,$d' > "$WRAP"
printf '\nensure_uplink_guard_state\n' >> "$WRAP"
sh "$WRAP"
grep -q 'iifname "sipa_eth\*"' "$STATE/nft.rules" || fail "case5: ensure_uplink_guard_state must upgrade standby table to full wifi_only guard"
echo "PASS case 5: wifi_first_v6_standby -> wifi_only upgrades to full wifi_only guard"

echo "ALL WIFI_FIRST IPV6 TESTS PASSED (5/5)"

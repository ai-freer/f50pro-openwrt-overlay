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

# Mock uci (get/set/delete/commit backed by $MOCK_STATE/uci.kv)
cat > "$MOCK_BIN/uci" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-q" ]; then shift; fi
cmd="${1:-}"; shift || true
kv="$MOCK_STATE/uci.kv"
touch "$kv"
case "$cmd" in
    get)
        key="${1:-}"
        awk -F= -v k="$key" '$1==k {print substr($0, length(k)+2); found=1; exit} END{exit (found?0:1)}' "$kv"
        ;;
    set)
        pair="${1:-}"
        key="${pair%%=*}"
        awk -F= -v k="$key" '$1!=k' "$kv" > "$kv.tmp" && mv "$kv.tmp" "$kv"
        printf '%s\n' "$pair" >> "$kv"
        ;;
    delete)
        key="${1:-}"
        awk -F= -v k="$key" '$1!=k' "$kv" > "$kv.tmp" && mv "$kv.tmp" "$kv"
        ;;
    commit)
        printf 'uci commit %s\n' "${1:-}" >> "$MOCK_STATE/actions.log"
        ;;
esac
exit 0
EOF
chmod 755 "$MOCK_BIN/uci"

# Mock jsonfilter via python3
cat > "$MOCK_BIN/jsonfilter" <<'EOF'
#!/bin/sh
exec python3 -c '
import json, re, sys
expr = None
infile = None
args = sys.argv[1:]
i = 0
while i < len(args):
    if args[i] == "-e" and i + 1 < len(args):
        expr = args[i + 1]
        i += 2
    elif args[i] == "-i" and i + 1 < len(args):
        infile = args[i + 1]
        i += 2
    else:
        i += 1
if not expr:
    sys.exit(1)
try:
    raw = open(infile, encoding="utf-8").read() if infile is not None else sys.stdin.read()
    data = json.loads(raw or "null")
except Exception:
    sys.exit(1)
if not expr.startswith("@"):
    sys.exit(1)
rest = expr[1:]
cur = data
while rest:
    m = re.match(r"\.([A-Za-z0-9_-]+)", rest)
    if m:
        key = m.group(1)
        if isinstance(cur, dict) and key in cur:
            cur = cur[key]
            rest = rest[m.end():]
            continue
        sys.exit(1)
    m = re.match(r"\[\"([^\"]+)\"\]", rest)
    if m:
        key = m.group(1)
        if isinstance(cur, dict) and key in cur:
            cur = cur[key]
            rest = rest[m.end():]
            continue
        sys.exit(1)
    m = re.match(r"\[([0-9]+)\]", rest)
    if m:
        idx = int(m.group(1))
        if isinstance(cur, list) and 0 <= idx < len(cur):
            cur = cur[idx]
            rest = rest[m.end():]
            continue
        sys.exit(1)
    sys.exit(1)
if cur is None:
    sys.exit(1)
if isinstance(cur, bool):
    print("true" if cur else "false")
else:
    print(cur)
' "$@"
EOF
chmod 755 "$MOCK_BIN/jsonfilter"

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
if [ "${1:-}" = "route" ] && [ "${2:-}" = "replace" ] && [ "${3:-}" = "default" ] && [ "${4:-}" = "dev" ]; then
    dev="$5"
    shift 5
    printf 'default dev %s %s\n' "$dev" "$*" > "$MOCK_STATE/route_${fam}_${dev}"
    printf 'ip %s route replace default dev %s %s\n' "$fam" "$dev" "$*" >> "$MOCK_STATE/actions.log"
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

# Mock ubus (supports wan status/renew and network reload)
cat > "$MOCK_BIN/ubus" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-t" ]; then shift 2; fi
if [ "${1:-}" = "call" ] && [ "${2:-}" = "network.interface.wan" ] && [ "${3:-}" = "status" ]; then
    [ -s "$MOCK_STATE/wan_status.json" ] && cat "$MOCK_STATE/wan_status.json" || exit 1
    exit 0
fi
if [ "${1:-}" = "call" ] && [ "${2:-}" = "network.interface.wan" ] && [ "${3:-}" = "renew" ]; then
    echo "ubus wan renew" >> "$MOCK_STATE/actions.log"
    exit 0
fi
if [ "${1:-}" = "call" ] && [ "${2:-}" = "network" ] && [ "${3:-}" = "reload" ]; then
    echo "ubus network reload" >> "$MOCK_STATE/actions.log"
    exit 0
fi
exit 1
EOF
chmod 755 "$MOCK_BIN/ubus"

# Mock ifup / iw / killall
cat > "$MOCK_BIN/ifup" <<'EOF'
#!/bin/sh
printf 'ifup %s\n' "$*" >> "$MOCK_STATE/actions.log"
exit 0
EOF
chmod 755 "$MOCK_BIN/ifup"

cat > "$MOCK_BIN/iw" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$MOCK_BIN/iw"

cat > "$MOCK_BIN/killall" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$MOCK_BIN/killall"

# Mock mu300 helpers and Board 6 card mapping
MU300_TEST_BIN="$TMP/mu300-bin"
SIM_SHARED="$TMP/sim-shared"
mkdir -p "$MU300_TEST_BIN" "$SIM_SHARED"
mkfifo "$SIM_SHARED/cmd"

cat > "$TMP/card.sh" <<'EOF'
f50pro_card_map() {
    case "${1:-}:${2:-}" in
        6:3) echo "0 ext" ;;
        6:1) echo "1 int" ;;
        *) return 1 ;;
    esac
}
EOF

cat > "$MU300_TEST_BIN/mu300-physical-sim" <<'EOF'
#!/bin/sh
if [ -s "$MOCK_STATE/phys_status.json" ]; then
    cat "$MOCK_STATE/phys_status.json"
else
    echo '{"ready":true,"board_id":6,"active_card":3,"logical_cards":[3,1]}'
fi
EOF
chmod 755 "$MU300_TEST_BIN/mu300-physical-sim"

cat > "$MU300_TEST_BIN/mu300-sim-env" <<'EOF'
mu300_sim_env() {
    MU300_SIM_SHARED="$F50PRO_TEST_SIM_SHARED"
    return 0
}
EOF
chmod 755 "$MU300_TEST_BIN/mu300-sim-env"

cat > "$MU300_TEST_BIN/mu300-at" <<'EOF'
#!/bin/sh
cmd=""
for a in "$@"; do cmd="$a"; done
case "$cmd" in
    *"+CPIN?"*)
        echo "+CPIN: READY"
        echo "OK"
        ;;
    *"+CEREG?"*)
        if [ -s "$MOCK_STATE/at_reg.txt" ]; then
            cat "$MOCK_STATE/at_reg.txt"
        else
            echo "+C5GREG: 0,1"
            echo "OK"
        fi
        ;;
    *"+COPS?"*)
        echo '+COPS: 0,2,"46006",11'
        echo "OK"
        ;;
    *"+CRSM"*)
        echo "ERROR"
        ;;
    *)
        echo "OK"
        ;;
esac
EOF
chmod 755 "$MU300_TEST_BIN/mu300-at"

cat > "$MU300_TEST_BIN/mu300-radio-allowed" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$MU300_TEST_BIN/mu300-radio-allowed"

cat > "$MU300_TEST_BIN/quota" <<'EOF'
#!/bin/sh
rc="$(cat "$MOCK_STATE/quota_rc" 2>/dev/null || echo 0)"
exit "$rc"
EOF
chmod 755 "$MU300_TEST_BIN/quota"

export PATH="$MOCK_BIN:$PATH"
export MOCK_STATE="$STATE"
export MU300_BIN="$MU300_TEST_BIN"
export MU300_RUN="$TMP/run"
export F50PRO_CARD_LIB="$TMP/card.sh"
export F50PRO_MODEM_LOCK_FILE="$TMP/run/spactcard.lock"
export F50PRO_TEST_SIM_SHARED="$SIM_SHARED"
export MU300_QUOTA_TOOL="$MU300_TEST_BIN/quota"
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

reset_dual_wake_env() {
    rm -f "$F50PRO_MODE_FILE" "$STATE/nft.rules" "$STATE/ip_flush.log" "$STATE/rs.log" \
        "$STATE/logger.log" "$STATE/actions.log" "$STATE/at_reg.txt" "$STATE/quota_rc" \
        "$STATE/route_-4_phy0-sta0" "$STATE/route_-6_phy0-sta0" \
        "$STATE/route_-4_sipa_eth0" "$STATE/route_-6_sipa_eth0" \
        "$MU300_RUN/mu300-mobile-data-manual-down" "$MU300_RUN/mu300/f50pro-switch-incomplete"
    : > "$STATE/actions.log"
    echo 0 > "$STATE/quota_rc"
    echo 1 > "$SYSFS/sipa_eth0/accept_ra_defrtr"
    cat > "$STATE/uci.kv" <<'EOF'
wireless.wwan_sta.network=wwan
wireless.wwan_sta.disabled=0
network.wan.disabled=0
network.wan.auto=0
network.wwan.defaultroute=1
network.wan.metric=50
network.wwan.metric=10
unisoc_modem.main.allow_roaming0=0
unisoc_modem.main.allow_roaming1=0
f50pro_keys.main.led_feedback=0
EOF
    echo '{"up":false,"pending":false,"autostart":false}' > "$STATE/wan_status.json"
}

uci_get_mock() {
    awk -F= -v k="$1" '$1==k {print substr($0, length(k)+2); exit}' "$STATE/uci.kv"
}

# Case 6: wifi_only (wan stranded down) -> route-mode cell_first wakes wan with ifup wan
reset_dual_wake_env
echo "wifi_only" > "$F50PRO_MODE_FILE"
printf 'table inet f50pro_uplink_guard { iifname "sipa_eth*" drop }\n' > "$STATE/nft.rules"
echo 0 > "$SYSFS/sipa_eth0/accept_ra_defrtr"
OUT="$("$DISPATCH" route-mode cell_first)"
printf '%s' "$OUT" | grep -q '"ok":1' || fail "case6: expected ok:1, got $OUT"
[ ! -e "$F50PRO_MODE_FILE" ] || fail "case6: expected MODE_FILE removed"
[ "$(uci_get_mock network.wan.metric)" = "10" ] || fail "case6: expected wan.metric=10"
[ "$(uci_get_mock network.wwan.metric)" = "40" ] || fail "case6: expected wwan.metric=40"
[ ! -s "$STATE/nft.rules" ] || fail "case6: expected uplink guard cleared"
[ "$(cat "$SYSFS/sipa_eth0/accept_ra_defrtr")" = "1" ] || fail "case6: expected accept_ra_defrtr=1"
grep -q '^ifup wan$' "$STATE/actions.log" || fail "case6: expected ifup wan to wake stranded bearer"
echo "PASS case 6: wifi_only -> route-mode cell_first clears guard and wakes stranded wan"

# Case 7: wifi_first with Wi-Fi disconnected and wan stranded down -> wakes cellular failover
reset_dual_wake_env
OUT="$("$DISPATCH" route-mode wifi_first)"
printf '%s' "$OUT" | grep -q '"ok":1' || fail "case7: expected ok:1, got $OUT"
[ "$(uci_get_mock network.wan.metric)" = "50" ] || fail "case7: expected wan.metric=50"
[ "$(uci_get_mock network.wwan.metric)" = "10" ] || fail "case7: expected wwan.metric=10"
grep -q '^ifup wan$' "$STATE/actions.log" || fail "case7: expected ifup wan for standby failover"
echo "PASS case 7: route-mode wifi_first wakes stranded cellular failover wan"

# Case 8: guardrails block ifup wan (pending, manual-down, roaming blocked, quota exceeded)
# 8a: pending=true
reset_dual_wake_env
echo '{"up":false,"pending":true,"autostart":true}' > "$STATE/wan_status.json"
"$DISPATCH" route-mode cell_first >/dev/null
! grep -q '^ifup wan$' "$STATE/actions.log" || fail "case8a: pending=true must not trigger ifup wan"
# 8b: manual-down marker
reset_dual_wake_env
touch "$MU300_RUN/mu300-mobile-data-manual-down"
"$DISPATCH" route-mode cell_first >/dev/null
! grep -q '^ifup wan$' "$STATE/actions.log" || fail "case8b: manual-down must not trigger ifup wan"
# 8c: roaming blocked (slot 0, +C5GREG: 0,5, allow_roaming0=0)
reset_dual_wake_env
printf '+C5GREG: 0,5\nOK\n' > "$STATE/at_reg.txt"
"$DISPATCH" route-mode cell_first >/dev/null
! grep -q '^ifup wan$' "$STATE/actions.log" || fail "case8c: roaming blocked must not trigger ifup wan"
# 8d: quota exceeded (rc=9)
reset_dual_wake_env
echo 9 > "$STATE/quota_rc"
"$DISPATCH" route-mode cell_first >/dev/null
! grep -q '^ifup wan$' "$STATE/actions.log" || fail "case8d: quota exceeded must not trigger ifup wan"
echo "PASS case 8: guardrails block ifup wan (pending, manual-down, roaming, quota)"

# Case 9: wan already up=true with missing IPv4 default route -> renew + restore metric-10 default, no ifup wan
reset_dual_wake_env
echo "wifi_only" > "$F50PRO_MODE_FILE"
echo '{"up":true,"pending":false,"autostart":true,"l3_device":"sipa_eth0","ipv4-address":[{"address":"198.51.100.2"}]}' > "$STATE/wan_status.json"
OUT="$("$DISPATCH" route-mode cell_first)"
printf '%s' "$OUT" | grep -q '"ok":1' || fail "case9: expected ok:1, got $OUT"
! grep -q '^ifup wan$' "$STATE/actions.log" || fail "case9: up=true must not call ifup wan"
grep -q '^ubus wan renew$' "$STATE/actions.log" || fail "case9: up=true must call wan renew"
grep -q 'metric 10' "$STATE/route_-4_sipa_eth0" || fail "case9: expected IPv4 default route restored with metric 10"
echo "PASS case 9: route-mode cell_first with up=true renews and restores missing IPv4 default route"

# Case 10: standby-guard semantics for wifi_first (autostart=true yields to netifd; autostart=false wakes wan)
reset_dual_wake_env
cat > "$STATE/uci.kv" <<'EOF'
wireless.wwan_sta.network=wwan
wireless.wwan_sta.disabled=0
network.wan.disabled=0
network.wan.auto=1
network.wwan.defaultroute=1
network.wan.metric=50
network.wwan.metric=10
unisoc_modem.main.allow_roaming0=0
unisoc_modem.main.allow_roaming1=0
f50pro_keys.main.led_feedback=0
EOF
WRAP_WAKE="$TMP/run-wake-check.sh"
sed '$d' "$DISPATCH" | sed '/^cmd=/,$d' > "$WRAP_WAKE"
printf '\nensure_cellular_wan_up "standby-guard"\n' >> "$WRAP_WAKE"
echo '{"up":false,"pending":false,"autostart":true}' > "$STATE/wan_status.json"
sh "$WRAP_WAKE"
! grep -q '^ifup wan$' "$STATE/actions.log" || fail "case10a: autostart=true must yield to netifd"
echo '{"up":false,"pending":false,"autostart":false}' > "$STATE/wan_status.json"
sh "$WRAP_WAKE"
grep -q '^ifup wan$' "$STATE/actions.log" || fail "case10b: autostart=false in wifi_first must wake stranded wan"
echo "PASS case 10: standby-guard yields when autostart=true and wakes stranded wan when autostart=false"

# Case 11: power-cut stale $MODE_FILE (wifi_only) vs dual-uplink UCI -> reconcile removes stale mode file
reset_dual_wake_env
echo "wifi_only" > "$F50PRO_MODE_FILE"
cat > "$STATE/uci.kv" <<'EOF'
network.wan.disabled=0
network.wan.auto=1
network.wwan.defaultroute=1
network.wan.metric=10
network.wwan.metric=40
f50pro_keys.main.led_feedback=0
EOF
WRAP_RECON="$TMP/run-reconcile-mode.sh"
sed '$d' "$DISPATCH" | sed '/^cmd=/,$d' > "$WRAP_RECON"
printf '\nreconcile_persisted_mode_with_uci\nget_current_data_mode\n' >> "$WRAP_RECON"
RECON_MODE="$(sh "$WRAP_RECON" | tail -n 1)"
[ ! -f "$F50PRO_MODE_FILE" ] || fail "case11: stale MODE_FILE must be removed when UCI is dual-uplink"
[ "$RECON_MODE" = "cell_first" ] || fail "case11: expected cell_first after reconcile, got $RECON_MODE"
echo "PASS case 11: reconcile_persisted_mode_with_uci clears stale wifi_only mode file after power cut"

# Case 12: wifi_only + peer ifdown (wan) restores resolv.conf.auto from wwan inactive.dns-server
RESOLV_DIR="$TMP/resolv.conf.d"
mkdir -p "$RESOLV_DIR"
printf '# Interface wwan\n' > "$RESOLV_DIR/resolv.conf.auto"
DISPATCH_RES="$TMP/f50pro-key-dispatch-resolv.sh"
sed "s|/tmp/resolv.conf.d|$RESOLV_DIR|g" "$DISPATCH" > "$DISPATCH_RES"
chmod 755 "$DISPATCH_RES"
echo "wifi_only" > "$F50PRO_MODE_FILE"
cat > "$STATE/wwan_status.json" <<'EOF'
{"up":true,"l3_device":"phy0-sta0","ipv4-address":[{"address":"198.51.100.34"}],"dns-server":[],"inactive":{"dns-server":["198.51.100.53"],"route":[{"target":"0.0.0.0","mask":0,"nexthop":"198.51.100.1"}]}}
EOF
cat > "$MOCK_BIN/ubus" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-t" ]; then shift 2; fi
if [ "${1:-}" = "call" ] && [ "${2:-}" = "network.interface.wan" ] && [ "${3:-}" = "status" ]; then
    [ -s "$MOCK_STATE/wan_status.json" ] && cat "$MOCK_STATE/wan_status.json" || exit 1
    exit 0
fi
if [ "${1:-}" = "call" ] && [ "${2:-}" = "network.interface.wwan" ] && [ "${3:-}" = "status" ]; then
    [ -s "$MOCK_STATE/wwan_status.json" ] && cat "$MOCK_STATE/wwan_status.json" || exit 1
    exit 0
fi
if [ "${1:-}" = "call" ] && [ "${2:-}" = "network.interface.wan" ] && [ "${3:-}" = "renew" ]; then
    echo "ubus wan renew" >> "$MOCK_STATE/actions.log"
    exit 0
fi
if [ "${1:-}" = "call" ] && [ "${2:-}" = "network" ] && [ "${3:-}" = "reload" ]; then
    echo "ubus network reload" >> "$MOCK_STATE/actions.log"
    exit 0
fi
exit 1
EOF
chmod 755 "$MOCK_BIN/ubus"
cat > "$MOCK_BIN/ucode" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-e" ]; then
    shift
    script="$1"
    shift
    exec python3 - "$script" "$@" <<'PY'
import json, os, re, sys
script = sys.argv[1]
if "resolv.conf.auto" in script:
    st = json.loads(sys.argv[2] or "{}")
    iface = sys.argv[3]
    dns = []
    for arr in (st.get("dns-server"), (st.get("inactive") or {}).get("dns-server")):
        if not dns and isinstance(arr, list):
            for x in arr:
                if isinstance(x, str) and x and x not in dns:
                    dns.append(x)
    if not dns:
        sys.exit(0)
    m = re.search(r'writefile\("([^"]+/resolv\.conf\.auto\.tmp)"', script)
    target_tmp = m.group(1)
    target = target_tmp[:-4]
    os.makedirs(os.path.dirname(target), exist_ok=True)
    body = f"# Interface {iface}\n" + "".join(f"nameserver {d}\n" for d in dns)
    with open(target_tmp, "w", encoding="utf-8") as f:
        f.write(body)
    os.replace(target_tmp, target)
    sys.exit(0)
sys.exit(0)
PY
fi
exit 0
EOF
chmod 755 "$MOCK_BIN/ucode"
ACTION=ifdown INTERFACE=wan F50PRO_KEY_DISPATCH="$DISPATCH_RES" sh "$HOTPLUG_SRC"
grep -q '^nameserver 198\.51\.100\.53$' "$RESOLV_DIR/resolv.conf.auto" || fail "case12: expected resolv.conf.auto restored from inactive.dns-server, got: $(cat "$RESOLV_DIR/resolv.conf.auto")"
echo "PASS case 12: wifi_only peer ifdown (wan) restores resolv.conf.auto from wwan inactive.dns-server"

# Case 13: cell_only defaults to exclusive_5g and disables saved wwan_sta cleanly while honoring explicit seamless override
cat > "$STATE/uci.kv" <<'EOF'
network.wan.disabled=0
network.wan.auto=1
network.wwan.disabled=0
network.wwan.auto=1
network.wwan.defaultroute=0
network.wwan.peerdns=0
wireless.radio0.disabled=0
wireless.radio0.band=5g
wireless.radio0.channel=auto
wireless.radio0.htmode=HE80
wireless.default_radio0.disabled=0
wireless.wwan_sta.ssid=Office_Test
wireless.wwan_sta.disabled=0
wireless.wwan_sta.f50pro_band=5g
EOF
echo "cell_only" > "$F50PRO_MODE_FILE"
export F50PRO_POLICY_FILE="$TMP/etc-f50pro-repeater-policy"
rm -f "$F50PRO_POLICY_FILE"
cat > "$MOCK_BIN/wifi" <<'EOF'
#!/bin/sh
echo "wifi $*" >> "$MOCK_STATE/wifi.calls"
exit 0
EOF
chmod 755 "$MOCK_BIN/wifi"
cat > "$MOCK_BIN/ifdown" <<'EOF'
#!/bin/sh
echo "ifdown $*" >> "$MOCK_STATE/ifdown.calls"
exit 0
EOF
chmod 755 "$MOCK_BIN/ifdown"
cat > "$MOCK_BIN/iw" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "dev" ] && [ "${2:-}" = "phy0-sta0" ] && [ "${3:-}" = "info" ]; then
    exit 1
fi
if [ "${1:-}" = "dev" ] && [ "${2:-}" = "phy0-ap0" ] && [ "${3:-}" = "info" ]; then
    printf 'Interface phy0-ap0\n\tssid TestAP\n\tchannel 149\n'
    exit 0
fi
exit 0
EOF
chmod 755 "$MOCK_BIN/iw"
: > "$STATE/wifi.calls"
: > "$STATE/ifdown.calls"
"$DISPATCH" reconcile-wifi-profile
grep -qx 'wireless.wwan_sta.disabled=1' "$STATE/uci.kv" || fail "case13: expected wwan_sta.disabled=1 in default exclusive_5g"
grep -qx 'wireless.wwan_sta.ssid=Office_Test' "$STATE/uci.kv" || fail "case13: saved wwan_sta.ssid must be preserved"
grep -qx 'network.wwan.auto=0' "$STATE/uci.kv" || fail "case13: expected network.wwan.auto=0"
grep -qx 'ifdown wwan' "$STATE/ifdown.calls" || fail "case13: expected ifdown wwan"

# Explicit seamless policy must leave wwan_sta.disabled untouched
sed -i.bak 's/^wireless.wwan_sta.disabled=1$/wireless.wwan_sta.disabled=0/' "$STATE/uci.kv" && rm -f "$STATE/uci.kv.bak"
echo "UPLINK_SWITCH_MODE=seamless" > "$F50PRO_POLICY_FILE"
"$DISPATCH" reconcile-wifi-profile
grep -qx 'wireless.wwan_sta.disabled=0' "$STATE/uci.kv" || fail "case13: explicit seamless policy must preserve wwan_sta.disabled=0"
rm -f "$F50PRO_POLICY_FILE"
echo "PASS case 13: cell_only defaults to exclusive_5g (disables STA, keeps SSID) and respects explicit seamless override"

# Case 14: apply.sh repeater ap_missing_secs patch targets only the line before sta_ssid= and is idempotent
REP_MOCK="$TMP/f50pro-wifi-repeater.sh"
cat > "$REP_MOCK" <<'EOF'
#!/bin/sh
cmd_watchdog() {
    local ap_missing_secs=0 sta_sec="wwan_sta" sta_ssid=""
    if [ -z "$sta_sec" ]; then
        ap_missing_secs=0
    fi
    ap_missing_secs=0
    sta_ssid="$(uci -q get "wireless.$sta_sec.ssid")"
    echo "$ap_missing_secs:$sta_ssid"
}
EOF
PATCH_SNIPPET="$TMP/patch-repeater.sh"
awk '/^REPEATER_SCRIPT="/,/^fi$/' "$APPLY_SRC" > "$PATCH_SNIPPET"
F50PRO_REPEATER_SCRIPT="$REP_MOCK" sh "$PATCH_SNIPPET"
sh -n "$REP_MOCK" || fail "case14: patched repeater script failed sh -n"
[ "$(grep -c 'ap_missing_secs=0' "$REP_MOCK")" -eq 3 ] || fail "case14: expected local + case0 + guarded line"
grep -q '^        ap_missing_secs=0$' "$REP_MOCK" || fail "case14: case0 reset must remain unchanged"
grep -q '^    \[ "\$(cat /etc/f50pro-data-mode 2>/dev/null || true)" = "cell_only" \] || ap_missing_secs=0$' "$REP_MOCK" || fail "case14: expected cell_only guard before sta_ssid="
cp "$REP_MOCK" "$REP_MOCK.once"
F50PRO_REPEATER_SCRIPT="$REP_MOCK" sh "$PATCH_SNIPPET"
cmp -s "$REP_MOCK.once" "$REP_MOCK" || fail "case14: repeater patch must be idempotent"
echo "PASS case 14: apply.sh patches only the buggy ap_missing_secs reset line and is idempotent"

echo "ALL WIFI_FIRST IPV6 TESTS PASSED (14/14)"

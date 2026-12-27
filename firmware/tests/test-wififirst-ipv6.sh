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
[ "${FAIL_ROUTE_LOCK:-0}:$*" != "1:-w 10 5" ] || exit 1
if [ "${ROUTE_FAULT:-}:$*" = "lock2:-w 10 5" ] && grep -q 'ubus network reload' "$MOCK_STATE/actions.log"; then
    exit 1
fi
exit 0
EOF
chmod 755 "$MOCK_BIN/flock"

# Simulate failure removing the exclusive marker without modifying other files.
cat > "$MOCK_BIN/rm" <<'EOF'
#!/bin/sh
if [ "${ROUTE_FAULT:-}" = marker ] && [ "${2:-}" = "$F50PRO_MODE_FILE" ]; then exit 1; fi
exec /bin/rm "$@"
EOF
chmod 755 "$MOCK_BIN/rm"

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
        awk -F= -v k="$key" '$1==k {print substr($0, length(k)+2); found=1; exit} END{exit (found?0:1)}' "$kv" || exit 1
        ;;
    set)
        pair="${1:-}"
        if [ -n "${FAIL_SET:-}" ] && [ "$pair" = "$FAIL_SET" ] && [ ! -f "$MOCK_STATE/failed" ]; then
            touch "$MOCK_STATE/failed"
            exit 1
        fi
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
        if [ "${1:-}" = network ]; then
            if [ "${FAIL_COMMIT:-0}" = 1 ] && [ ! -f "$MOCK_STATE/failed" ]; then
                touch "$MOCK_STATE/failed"
                exit 1
            fi
            cp "$kv" "$MOCK_STATE/persisted.kv" || exit 1
        fi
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
args = sys.argv[1:]
i = 0
while i < len(args):
    if args[i] == "-e" and i + 1 < len(args):
        expr = args[i + 1]
        i += 2
    else:
        i += 1
if not expr:
    sys.exit(1)
try:
    data = json.loads(sys.stdin.read() or "null")
except Exception:
    sys.exit(1)
if expr in ("@.route[@.mask=0].nexthop", "@.inactive.route[@.mask=0].nexthop"):
    obj = data.get("inactive", {}) if expr.startswith("@.inactive") else data
    for r in obj.get("route", []):
        if r.get("mask") == 0 and r.get("nexthop"):
            print(r["nexthop"])
    sys.exit(0)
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
if [ "$*" = "addr show dev phy0-sta0" ]; then
    echo '    inet 192.0.2.2/24 scope global phy0-sta0'
    exit 0
fi
if [ "${1:-}" = "route" ] && [ "${2:-}" = "show" ] && [ "${3:-}" = "default" ] && [ "${4:-}" = "dev" ]; then
    dev="$5"
    f="$MOCK_STATE/route_${fam}_${dev}"
    [ -s "$f" ] && cat "$f"
    exit 0
fi
routes() {
    for f in "$MOCK_STATE/route_${fam}_"*; do [ ! -f "$f" ] || cat "$f"; done
}
if [ "$*" = "route show default" ]; then
    [ "${ROUTE_FAULT:-}" != unreadable ] || exit 1
    routes
    exit 0
fi
if [ "${1:-} ${2:-}" = "route get" ]; then
    if [ "${ROUTE_FAULT:-}" = stale_lookup ]; then echo "223.5.5.5 dev sipa_eth0"; exit 0; fi
    routes | awk '{
        m=0; for(i=1;i<NF;i++) if($i=="metric") m=$(i+1)+0
        if (!NR || !best || m<metric) { best=$0; metric=m }
    } END { if(best) print best; else exit 1 }'
    exit $?
fi
if [ "${1:-} ${2:-} ${3:-}" = "route replace default" ] ||
   [ "${1:-} ${2:-} ${3:-}" = "route del default" ]; then
    op="$2"; shift 2
    args="$*"; dev=; metric=0
    while [ "$#" -gt 0 ]; do
        case "$1" in dev) dev=$2 ;; metric) metric=$2 ;; esac
        shift
    done
    echo "ip $fam route $op $args" >> "$MOCK_STATE/actions.log"
    if [ "$dev" = phy0-sta0 ] && [ "$op" = replace ]; then
        case "${ROUTE_FAULT:-}" in
            reject_sta) exit 1 ;;
            ignore_sta) exit 0 ;;
        esac
    fi
    [ "${ROUTE_FAULT:-}:$op" != reject_delete:del ] || exit 1
    for f in "$MOCK_STATE/route_${fam}_"*; do
        [ -f "$f" ] || continue
        if [ "$op" = del ] && [ "$f" != "$MOCK_STATE/route_${fam}_${dev}" ]; then continue; fi
        awk -v want="$metric" '{m=0; for(i=1;i<NF;i++)if($i=="metric")m=$(i+1); if(m!=want)print}' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    done
    if [ "$op" = replace ]; then
        printf '%s\n' "$args" >> "$MOCK_STATE/route_${fam}_${dev}"
    fi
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
if [ "$*" = "list tables" ]; then
    [ "${ROUTE_FAULT:-}" != nft_list ] || exit 1
    [ ! -s "$MOCK_STATE/nft.rules" ] || echo 'table inet f50pro_uplink_guard'
    exit 0
fi
case "${1:-} ${2:-} ${3:-} ${4:-}" in
    "list table inet f50pro_uplink_guard")
        [ "${ROUTE_FAULT:-}" != nft_read ] || exit 1
        if [ -s "$MOCK_STATE/nft.rules" ]; then
            sed 's/icmpv6 type no-route/icmpv6 no-route/g' "$MOCK_STATE/nft.rules"
            exit 0
        fi
        exit 1
        ;;
    "delete table inet f50pro_uplink_guard")
        [ "${ROUTE_FAULT:-}" != nft_delete ] || exit 1
        [ "${ROUTE_FAULT:-}" != nft_ignore ] || exit 0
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

# No calls to real ucode, even if present on the development machine.
printf '%s\n' '#!/bin/sh' 'exit 0' > "$MOCK_BIN/sleep"
chmod 755 "$MOCK_BIN/sleep"
printf '%s\n' '#!/bin/sh' 'exit 1' > "$MOCK_BIN/ucode"
chmod 755 "$MOCK_BIN/ucode"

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
    [ "${ROUTE_FAULT:-}" != reload ] || exit 1
    exit 0
fi
if [ "$*" = "call network.interface.wwan status" ]; then
    [ -f "$MOCK_STATE/wwan_status.json" ] || exit 1
    cat "$MOCK_STATE/wwan_status.json"
    exit 0
fi
if [ "$*" = "call network.interface.wwan renew" ]; then
    echo "ubus wwan renew" >> "$MOCK_STATE/actions.log"
    if [ -f "$MOCK_STATE/renew.json" ]; then mv "$MOCK_STATE/renew.json" "$MOCK_STATE/wwan_status.json"; fi
    exit 0
fi
exit 1
EOF
chmod 755 "$MOCK_BIN/ubus"

# Mock ifup / iw / killall
cat > "$MOCK_BIN/ifup" <<'EOF'
#!/bin/sh
printf 'ifup %s\n' "$*" >> "$MOCK_STATE/actions.log"
if [ "$1" = wan ] && [ "${NO_WAN:-0}" != 1 ]; then
    echo '{"up":true,"pending":false,"l3_device":"sipa_eth0","ipv4-address":[{"address":"198.51.100.2"}]}' > "$MOCK_STATE/wan_status.json"
fi
exit 0
EOF
chmod 755 "$MOCK_BIN/ifup"

cat > "$MOCK_BIN/ifdown" <<'EOF'
#!/bin/sh
printf 'ifdown %s\n' "$*" >> "$MOCK_STATE/actions.log"
EOF
chmod 755 "$MOCK_BIN/ifdown"

cat > "$MOCK_BIN/iw" <<'EOF'
#!/bin/sh
if [ "$*" = "dev phy0-sta0 link" ]; then
    if [ -e "$MOCK_STATE/linked" ]; then echo "Connected to TEST"; else echo "Not connected."; fi
fi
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
export F50PRO_UPLINK_GEN_FILE="$TMP/run/uplink-gen"
export F50PRO_POLICY_FILE="$TMP/repeater-policy"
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
    rm -f "$STATE/linked" "$STATE/wwan_status.json" "$STATE/renew.json" "$STATE/route_-4_vpn0"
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
if "$DISPATCH" route-mode cell_first >/dev/null; then fail "case8: no egress reported success"; fi
! grep -q '^ifup wan$' "$STATE/actions.log" || fail "case8a: pending=true must not trigger ifup wan"
# 8b: manual-down marker
reset_dual_wake_env
touch "$MU300_RUN/mu300-mobile-data-manual-down"
if "$DISPATCH" route-mode cell_first >/dev/null; then fail "case8: no egress reported success"; fi
! grep -q '^ifup wan$' "$STATE/actions.log" || fail "case8b: manual-down must not trigger ifup wan"
# 8c: roaming blocked (slot 0, +C5GREG: 0,5, allow_roaming0=0)
reset_dual_wake_env
printf '+C5GREG: 0,5\nOK\n' > "$STATE/at_reg.txt"
if "$DISPATCH" route-mode cell_first >/dev/null; then fail "case8: no egress reported success"; fi
! grep -q '^ifup wan$' "$STATE/actions.log" || fail "case8c: roaming blocked must not trigger ifup wan"
# 8d: quota exceeded (rc=9)
reset_dual_wake_env
echo 9 > "$STATE/quota_rc"
if "$DISPATCH" route-mode cell_first >/dev/null; then fail "case8: no egress reported success"; fi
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

# Case 12: booting a legacy equal-metric pre-dial snapshot must not create
# cell_first. Keep canonical dual snapshots, including intentionally equal
# metrics without an exclusive flag, outside this compatibility repair.
reset_dual_wake_env
echo wifi_only > "$F50PRO_MODE_FILE"
"$MOCK_BIN/uci" set network.wan.auto=1
"$MOCK_BIN/uci" set network.wan.metric=10
for fam in -4 -6; do
    echo "default dev sipa_eth0" > "$STATE/route_${fam}_sipa_eth0"
done
WRAP_BOOT="$TMP/run-boot-guard.sh"
sed '/^cmd=/,$d' "$DISPATCH" > "$WRAP_BOOT"
cat >> "$WRAP_BOOT" <<'EOF'
# Stop after boot routing reconciliation, before any SIM/modem work.
ensure_data_sim_actual_marker() { exit 0; }
cmd_boot_check
EOF
touch "$MU300_RUN/mu300-dual-radio-ready"
sh "$WRAP_BOOT"
[ "$(cat "$F50PRO_MODE_FILE")" = wifi_only ] || fail "case12: old wifi_only flag lost"
[ "$(uci_get_mock network.wan.auto)" = 0 ] || fail "case12: reboot would auto-start cell"
grep -q '^network.wan.auto=0$' "$STATE/persisted.kv" || fail "case12: restore was not committed"
grep -q '^ifdown wan$' "$STATE/actions.log" || fail "case12: booted WAN still active"
grep -q '^ifdown wan6$' "$STATE/actions.log" || fail "case12: booted WAN6 still active"
[ ! -e "$STATE/route_-4_sipa_eth0" ] && [ ! -e "$STATE/route_-6_sipa_eth0" ] || fail "case12: leaked cell defaults"
grep -q 'iifname "sipa_eth\*"' "$STATE/nft.rules" || fail "case12: missing exclusive guard"
[ "$(cat "$SYSFS/sipa_eth0/accept_ra_defrtr")" = 0 ] || fail "case12: cell RA default not suppressed"
: > "$STATE/actions.log"
sh "$WRAP_BOOT"
[ ! -s "$STATE/actions.log" ] || fail "case12: repeated boot mutated clean network config"
rm -f "$F50PRO_MODE_FILE"
"$MOCK_BIN/uci" set network.wan.auto=1
[ "$(sh "$WRAP_RECON")" = cell_first ] || fail "case12: forced unmarked dual into exclusive mode"
echo wifi_only > "$F50PRO_MODE_FILE"
"$MOCK_BIN/uci" set network.wan.metric=50
[ "$(sh "$WRAP_RECON")" = wifi_first ] && [ ! -e "$F50PRO_MODE_FILE" ] || fail "case12: lost explicit wifi_first"
echo "PASS case 12: legacy interrupted pre-dial restores wifi_only and blocks both cellular IP families"

# Case 13: execute the real cutover function with both hardware and every
# external network action isolated. A simulated power cut discards staged
# values and starts a fresh process from the last committed UCI snapshot.
WRAP_SWITCH="$TMP/run-exclusive.sh"
sed -e '/^cmd=/,$d' -e 's|/etc/init.d/packet_steering reload|:|' \
    -e 's|/usr/libexec/f50pro-wifi-repeater.sh trigger_reload|:|' "$DISPATCH" > "$WRAP_SWITCH"
cat >> "$WRAP_SWITCH" <<'EOF'
apply_repeater_wifi_profile() { return 0; }
read_switch_policy() { OLD_LINK_SLEEP_SEC=-1; UPLINK_SWITCH_MODE=exclusive_5g; }
notify_vowifi_uplink_cutover() { :; }
sync_active_resolv() { :; }
led_notify_refresh() { :; }
setsid() { :; }
sleep() { :; }
wan_is_ready_now() { [ -f "$MOCK_STATE/up-wan" ] && echo sipa_eth0; }
wwan_is_ready_now() { [ -f "$MOCK_STATE/up-wwan" ] && echo 'phy0-sta0|192.0.2.2|192.0.2.1'; }
ifup() {
    [ "$(uci -q get "network.$1.disabled" || echo 0)" != 1 ] || exit 71
    grep -q '^ubus network reload$' "$MOCK_STATE/actions.log" || exit 72
    [ "$STOP_AT" != prepare ] || exit 51
    [ "$STOP_AT" = unavailable ] || touch "$MOCK_STATE/up-$1"
}
route_lock_acquire() {
    [ "$STOP_AT" != committed ] || exit 52
    [ "$STOP_AT" != lock_fail ]
}
if apply_data_mode_internal "$1"; then exit 0; else exit 53; fi
EOF
setup_switch() {
    reset_dual_wake_env
    rm -f "$STATE"/up-* "$STATE/failed"
    "$MOCK_BIN/uci" set network.wwan.disabled=0
    case "$1" in
        wifi_only) echo wifi_only > "$F50PRO_MODE_FILE" ;;
        cell_only)
            echo cell_only > "$F50PRO_MODE_FILE"
            "$MOCK_BIN/uci" set network.wan.auto=1
            "$MOCK_BIN/uci" set network.wan.metric=10
            "$MOCK_BIN/uci" set network.wwan.defaultroute=0
            "$MOCK_BIN/uci" set network.wwan.auto=0
            "$MOCK_BIN/uci" set network.wwan.metric=50 ;;
        wifi_first) "$MOCK_BIN/uci" set network.wan.auto=1 ;;
        cell_first)
            "$MOCK_BIN/uci" set network.wan.auto=1
            "$MOCK_BIN/uci" set network.wan.metric=10
            "$MOCK_BIN/uci" set network.wwan.metric=40 ;;
    esac
    if [ -n "${2:-}" ]; then
        "$MOCK_BIN/uci" set "network.$2.disabled=1"
        "$MOCK_BIN/uci" set "network.$2.auto=1"
    fi
    cp "$STATE/uci.kv" "$STATE/persisted.kv"
}
switch_snapshot() {
    local rc=0 actual
    STOP_AT="$1" sh "$WRAP_SWITCH" "$2" || rc=$?
    [ "$rc" -eq "$3" ] || fail "case13: $1 -> $2 expected return $3, got $rc"
    cp "$STATE/persisted.kv" "$STATE/uci.kv"
    actual="$(sh "$WRAP_RECON")"
    [ "$actual" = "$4" ] || fail "case13: $1 -> $2 expected $4 after restart, got $actual"
}
for from in wifi_only cell_only wifi_first cell_first; do
    case "$from" in
        wifi_only|wifi_first) target=cell_only ;;
        cell_only|cell_first) target=wifi_only ;;
    esac
    setup_switch "$from"
    switch_snapshot prepare "$target" 51 "$from"
    ! grep -q '^uci commit network$' "$STATE/actions.log" || fail "case13: premature network commit"
    setup_switch "$from"
    switch_snapshot committed "$target" 52 "$target"
    setup_switch "$from"
    switch_snapshot complete "$target" 0 "$target"
    [ "$(cat "$F50PRO_MODE_FILE")" = "$target" ] || fail "case13: target not persisted"
done
for disabled in wan wwan; do
    case "$disabled" in
        wan) from=wifi_only; target=cell_only ;;
        wwan) from=cell_only; target=wifi_only ;;
    esac
    setup_switch "$from" "$disabled"
    switch_snapshot prepare "$target" 51 "$from"
    [ "$(uci_get_mock "network.$disabled.auto")" = 0 ] || fail "case13: prepared interface might autostart"
    setup_switch "$from" "$disabled"
    switch_snapshot complete "$target" 0 "$target"
done
echo "PASS case 13: pre-dial and post-commit power cuts retain the original or complete target policy"

# Case 14: timeouts, a rejected UCI write, a failed commit and a late lock
# failure must keep both runtime mode and the next boot on the prior policy.
for phase in unavailable lock_fail fail_write fail_commit; do
    setup_switch wifi_only
    echo previous > "$F50PRO_UPLINK_GEN_FILE"
    case "$phase" in
        # macOS sh can retain assignments on shell functions. Isolate fault injection.
        fail_write) (export FAIL_SET=network.wwan.defaultroute=0; switch_snapshot "$phase" cell_only 53 wifi_only) ;;
        fail_commit) (export FAIL_COMMIT=1; switch_snapshot "$phase" cell_only 53 wifi_only) ;;
        *) switch_snapshot "$phase" cell_only 53 wifi_only ;;
    esac
    [ "$(uci_get_mock network.wan.auto)" = 0 ] || fail "case14: $phase failed to restore WAN"
    [ "$(cat "$F50PRO_UPLINK_GEN_FILE")" = previous ] || fail "case14: $phase invalidated delayed teardown"
    [ "$(uci_get_mock network.wwan.defaultroute)" = 1 ] || fail "case14: $phase failed to restore Wi-Fi"
    grep -q 'iifname "sipa_eth\*"' "$STATE/nft.rules" || fail "case14: $phase did not restore guard"
done
echo "PASS case 14: cutover failures roll back instead of persisting a partial policy"

# Case 15: explicit dual mode must preserve the exclusive marker, guard and
# previous staged values when a write or commit fails.
for phase in fail_write fail_commit lock_fail; do
    setup_switch wifi_only
    echo previous > "$F50PRO_UPLINK_GEN_FILE"
    printf 'table inet f50pro_uplink_guard { iifname "sipa_eth*" drop }\n' > "$STATE/nft.rules"
    echo 0 > "$SYSFS/sipa_eth0/accept_ra_defrtr"
    "$MOCK_BIN/uci" set network.lan.pending=untouched
    sort "$STATE/uci.kv" > "$STATE/initial.kv"
    case "$phase" in
        fail_write) FAIL_SET=network.wwan.metric=40 "$DISPATCH" route-mode cell_first > "$STATE/result" && fail "case15: write error reported success" ;;
        fail_commit) FAIL_COMMIT=1 "$DISPATCH" route-mode cell_first > "$STATE/result" && fail "case15: commit error reported success" ;;
        lock_fail) FAIL_ROUTE_LOCK=1 "$DISPATCH" route-mode cell_first > "$STATE/result" && fail "case15: route lock error reported success" ;;
    esac
    grep -q '"ok":0' "$STATE/result" || fail "case15: missing failure result"
    [ "$(cat "$F50PRO_MODE_FILE")" = wifi_only ] || fail "case15: removed exclusive marker on error"
    grep -q 'iifname "sipa_eth\*"' "$STATE/nft.rules" || fail "case15: removed guard on error"
    [ "$(cat "$SYSFS/sipa_eth0/accept_ra_defrtr")" = 0 ] || fail "case15: enabled RA on error"
    sort "$STATE/uci.kv" | cmp -s "$STATE/initial.kv" - || fail "case15: $phase corrupted staged UCI"
    ! grep -q 'network.lan.pending' "$STATE/persisted.kv" || fail "case15: $phase committed unrelated edits"
    ! grep -q '^ifup wan$' "$STATE/actions.log" || fail "case15: $phase woke WAN"
    [ "$(cat "$F50PRO_UPLINK_GEN_FILE")" = previous ] || fail "case15: $phase invalidated delayed teardown"
    "$DISPATCH" sleep-old-link wifi_only previous
    grep -q '^ifdown wan$' "$STATE/actions.log" || fail "case15: $phase suppressed prior teardown"
done
setup_switch wifi_only
echo previous > "$F50PRO_UPLINK_GEN_FILE"
"$DISPATCH" route-mode cell_first > "$STATE/result"
[ "$(cat "$F50PRO_UPLINK_GEN_FILE")" != previous ] || fail "case15: successful switch kept old generation"
"$DISPATCH" sleep-old-link wifi_only previous
! grep -q '^ifdown wan$' "$STATE/actions.log" || fail "case15: stale delayed teardown ran after success"
echo "PASS case 15: failed dual-mode writes preserve exclusive policy and unrelated UCI edits"
# Keep multiple metrics in the mock. A no-op reload on an unchanged lease
# previously returned success while both defaults still pointed to cellular.
ready_sta() {
    touch "$STATE/linked"
    echo '{"up":true,"l3_device":"phy0-sta0","ipv4-address":[{"address":"192.0.2.2"}],"route":[{"target":"0.0.0.0","mask":1,"nexthop":"192.0.2.99"}],"inactive":{"route":[{"target":"0.0.0.0","mask":0,"nexthop":"192.0.2.1"}]}}' > "$STATE/wwan_status.json"
}
active_dual() {
    setup_switch wifi_first
    ready_sta
    echo '{"up":true,"l3_device":"sipa_eth0","ipv4-address":[{"address":"198.51.100.2"}]}' > "$STATE/wan_status.json"
    echo 'default dev sipa_eth0 metric 50' > "$STATE/route_-4_sipa_eth0"
    echo 'default via 192.0.2.1 dev phy0-sta0 metric 10' > "$STATE/route_-4_phy0-sta0"
    echo 'default dev vpn0 metric 90' > "$STATE/route_-4_vpn0"
}
active_dual
touch "$STATE/up-wan" "$STATE/up-wwan"
STOP_AT=complete sh "$WRAP_SWITCH" cell_only
[ ! -s "$STATE/route_-4_phy0-sta0" ] || fail "case16: exclusive target left STA route"
[ "$(cat "$STATE/route_-4_sipa_eth0")" = "default dev sipa_eth0 metric 10" ] || fail "case16: stale standby metric after exclusive switch"
# Recreate the two defaults left by an older installed version.
echo 'default dev sipa_eth0 metric 50' >> "$STATE/route_-4_sipa_eth0"
"$DISPATCH" route-mode wifi_first > "$STATE/result"
grep -q '"route_device":"phy0-sta0","fallback":false' "$STATE/result" || fail "case16: wrong egress"
[ "$(cat "$STATE/route_-4_sipa_eth0")" = "default dev sipa_eth0 metric 50" ] || fail "case16: duplicate cellular defaults"
[ "$(cat "$STATE/route_-4_phy0-sta0")" = "default via 192.0.2.1 dev phy0-sta0 metric 10" ] || fail "case16: missing DHCP route"
grep -q 'icmpv6 type no-route' "$STATE/nft.rules" || fail "case16: IPv6 leak"
"$DISPATCH" route-mode cell_first > "$STATE/result"
grep -q '"route_device":"sipa_eth0","fallback":false' "$STATE/result" || fail "case16: wrong cell_first egress"
[ "$(cat "$STATE/route_-4_phy0-sta0")" = "default via 192.0.2.1 dev phy0-sta0 metric 40" ] || fail "case16: stale STA metric"
[ "$(cat "$STATE/route_-4_sipa_eth0")" = "default dev sipa_eth0 metric 10" ] || fail "case16: stale cell metric"
grep -q '^default dev vpn0 metric 90$' "$STATE/route_-4_vpn0" || fail "case16: changed unrelated default"
echo "PASS case 16: both dual modes restore the actual route after an exclusive round trip"

for fault in reload reject_sta ignore_sta stale_lookup unreadable; do
    active_dual
    echo cell_only > "$F50PRO_MODE_FILE"
    rm -f "$STATE/route_-4_phy0-sta0"
    echo 'default dev sipa_eth0 metric 10' >> "$STATE/route_-4_sipa_eth0"
    if ROUTE_FAULT="$fault" "$DISPATCH" route-mode wifi_first > "$STATE/result"; then fail "case17: $fault reported success"; fi
    grep -q '"ok":0' "$STATE/result" || fail "case17: $fault missing failure result"
    if [ "$fault" = reload ]; then
        [ "$(cat "$F50PRO_MODE_FILE")" = cell_only ] || fail "case17: removed marker on failed reload"
    fi
done
active_dual
rm -f "$STATE/route_-4_phy0-sta0"
echo 'default dev vpn0 metric 10' > "$STATE/route_-4_vpn0"
if "$DISPATCH" route-mode wifi_first > "$STATE/result"; then fail "case17: route conflict"; fi
grep -q 'vpn0 metric 10' "$STATE/route_-4_vpn0" || fail "case17: displaced foreign route"
for fault in lock2 marker nft_list nft_read nft_delete nft_ignore; do
    setup_switch wifi_only
    echo previous > "$F50PRO_UPLINK_GEN_FILE"
    printf 'table inet f50pro_uplink_guard { iifname "sipa_eth*" drop }\n' > "$STATE/nft.rules"
    sort "$STATE/uci.kv" > "$STATE/initial.kv"
    if ROUTE_FAULT="$fault" "$DISPATCH" route-mode cell_first > "$STATE/result"; then fail "case17: $fault reported success"; fi
    grep -q '"ok":0' "$STATE/result" || fail "case17: $fault missing failure result"
    [ "$(cat "$F50PRO_UPLINK_GEN_FILE")" = previous ] || fail "case17: $fault lost prior gen"
    [ "$(cat "$F50PRO_MODE_FILE")" = wifi_only ] || fail "case17: $fault lost prior mode"
    grep -Fq 'iifname "sipa_eth*" drop' "$STATE/nft.rules" || fail "case17: $fault lost previous guard"
    sort "$STATE/persisted.kv" | cmp -s "$STATE/initial.kv" - || fail "case17: $fault failed persisted rollback"
    [ "$(grep -c '^ubus network reload$' "$STATE/actions.log")" = 2 ] || fail "case17: $fault missing rollback reload"
done
active_dual
rm -f "$STATE/route_-4_phy0-sta0"
echo 'default dev vpn0 metric 10' > "$STATE/route_-4_vpn0"
touch "$STATE/up-wan"
if STOP_AT=complete sh "$WRAP_SWITCH" cell_only; then fail "case17: exclusive mode replaced foreign default"; fi
grep -q 'vpn0 metric 10' "$STATE/route_-4_vpn0" || fail "case17: exclusive mode lost foreign route"
echo "PASS case 17: failed or ineffective writes, stale lookup and foreign routes are not success"

active_dual
mv "$STATE/wwan_status.json" "$STATE/renew.json"
echo '{"up":false,"pending":true}' > "$STATE/wwan_status.json"
rm -f "$STATE/route_-4_phy0-sta0"
"$DISPATCH" route-mode wifi_first > "$STATE/result"
grep -q 'ubus wwan renew' "$STATE/actions.log" || fail "case18: missing WWAN renew"
grep -q '"route_device":"phy0-sta0"' "$STATE/result" || fail "case18: late WWAN route absent"
active_dual
rm -f "$STATE/linked" "$STATE/route_-4_phy0-sta0"
echo 'default dev sipa_eth0 metric 10' >> "$STATE/route_-4_sipa_eth0"
if ROUTE_FAULT=reject_delete "$DISPATCH" route-mode wifi_first > "$STATE/result"; then fail "case18: stale metric survived delete"; fi
"$DISPATCH" route-mode wifi_first > "$STATE/result"
grep -q '"route_device":"sipa_eth0","fallback":true' "$STATE/result" || fail "case18: missing legal fallback"
[ "$(cat "$STATE/route_-4_sipa_eth0")" = "default dev sipa_eth0 metric 50" ] || fail "case18: stranded stale metric"
active_dual
echo '{"up":false,"pending":true}' > "$STATE/wan_status.json"
rm -f "$STATE/route_-4_sipa_eth0"
"$DISPATCH" route-mode cell_first > "$STATE/result"
grep -q '"route_device":"phy0-sta0","fallback":true' "$STATE/result" || fail "case18: missing legal Wi-Fi fallback"
echo "PASS case 18: late DHCP renewal and verified fallback are distinct"
echo "ALL WIFI_FIRST IPV6 TESTS PASSED (18/18)"

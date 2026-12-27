#!/bin/sh
# F50 Pro Configurable Multi-Click Key & Macro Execution Engine
# Reads gesture bindings & custom macros from UCI /etc/config/f50pro_keys

set -eu
export PATH="/usr/sbin:/usr/bin:/sbin:/bin:/opt/mu300/bin:/opt/mu300/busybox-bin"

BIN="${MU300_BIN:-/opt/mu300/bin}"
RUN="${MU300_RUN:-/run}"
KEYS_RUN_DIR="${F50PRO_KEYS_RUN_DIR:-/run/f50pro-keys}"
PROBE_STATE_FILE="$KEYS_RUN_DIR/probe-state.json"
MODEM_LOCK_FILE="${F50PRO_MODEM_LOCK_FILE:-/run/f50pro-spactcard.lock}"
REBOOT_BIN="${MU300_REBOOT:-/sbin/reboot}"
LOCK_FILE="${F50PRO_LOCK_FILE:-/run/f50pro-key-action.lock}"
LED_LOCK_FILE="${F50PRO_LED_LOCK_FILE:-/run/f50pro-led-flash.lock}"
CARD_LIB="${F50PRO_CARD_LIB:-/opt/mu300/lib/f50pro-card.sh}"
STATE_FILE="${F50PRO_STATE_FILE:-/etc/f50pro-valid-sims.json}"
MODE_FILE="${F50PRO_MODE_FILE:-/etc/f50pro-data-mode}"
POLICY_FILE="${F50PRO_POLICY_FILE:-/etc/f50pro-repeater-policy}"
UPLINK_GEN_FILE="${F50PRO_UPLINK_GEN_FILE:-$RUN/f50pro-uplink-gen}"
WWAN_GW_FILE="/run/f50pro-wwan-gw"
QOS_FILE="${F50PRO_QOS_FILE:-/tmp/run/f50pro-sim-qos.json}"
LED_NODES="wifi_red wifi_green wifi_blue net_red net_green net_blue sc27xx:red sc27xx:green"

log_msg() {
    logger -t f50pro-keys "$1" 2>/dev/null || true
}

ensure_keys_run_dir() {
    mkdir -p "$KEYS_RUN_DIR" 2>/dev/null || return 1
    chmod 700 "$KEYS_RUN_DIR" 2>/dev/null || return 1
}

write_probe_state() {
    local running="$1" phase="${2:-}" step="${3:-0}" total="${4:-0}" cur="${5:-}" orig_c="${6:-}" r0="${7:-}" r1="${8:-}"
    ensure_keys_run_dir || return 0
    ucode -e '
import * as fs from "fs";
let out = ARGV[0];
let tmp = sprintf("%s.%s.%d.tmp", out, fs.readlink("/proc/self") || "0", time());
let to_int = (s) => match(s || "", /^[0-9]+$/) ? int(s) : null;
let r0 = to_int(ARGV[7]), r1 = to_int(ARGV[8]);
let payload = {
    running: (ARGV[1] == "1"),
    pid: int(ARGV[9] || "0"),
    started_at: to_int(ARGV[10]),
    updated_at: time(),
    phase: ARGV[2] || "probing",
    step: int(ARGV[3] || "0"),
    total: int(ARGV[4] || "0"),
    current_card: to_int(ARGV[5]),
    orig_card: to_int(ARGV[6]),
    orig_routes: (r0 != null && r1 != null) ? [r0, r1] : null
};
let fh = fs.open(tmp, "wx", 0600);
if (fh) {
    let body = sprintf("%J\n", payload);
    let n = fh.write(body);
    let ok = (n == length(body)) && fh.flush();
    fh.close();
    if (ok && fs.rename(tmp, out)) exit(0);
    fs.unlink(tmp);
}
exit(1);
' "$PROBE_STATE_FILE" "$running" "$phase" "$step" "$total" "$cur" "$orig_c" "$r0" "$r1" "$$" "${PROBE_STARTED_AT:-$(date +%s)}" >/dev/null 2>&1 || true
}

has_repeater_ssid() {
    local s
    s="$(uci -q get wireless.wwan_sta.ssid || true)"
    [ -n "$s" ]
}

acquire_lock() {
    mkdir -p /run 2>/dev/null || true
    exec 9>"$LOCK_FILE"
    flock -n 9 || { exec 9>&- 2>/dev/null || true; return 1; }
    return 0
}

acquire_lock_wait() {
    local sec="${1:-4}"
    mkdir -p /run 2>/dev/null || true
    exec 9>"$LOCK_FILE"
    flock -w "$sec" 9 || { exec 9>&- 2>/dev/null || true; return 1; }
    return 0
}

release_lock() {
    flock -u 9 2>/dev/null || true
    exec 9>&- 2>/dev/null || true
}

# Short uplink-route lock (fd 5) shared with /etc/hotplug.d/iface/97-f50pro-data-mode.
# It covers only "default routes -> $MODE_FILE -> old-link cleanup -> resolv", so a
# hotplug event (which re-reads the mode under this lock) observes either the whole
# old state or the whole new one. Lock order is always key-action (fd 9) -> route
# (fd 5); the hotplug takes only this lock and its sync-resolv call takes none.
# Nothing run while holding it waits for netifd or hotplug: ifup/ifdown, network
# reload, wan renew, packet_steering and background spawns all happen outside, and
# a failed cutover releases it before rolling back. No deadlock is possible.
ROUTE_LOCK_FILE="${F50PRO_ROUTE_LOCK_FILE:-/run/f50pro-uplink-route.lock}"
ROUTE_LOCK_HELD=0

route_lock_acquire() {
    [ "$ROUTE_LOCK_HELD" = "1" ] && return 0
    mkdir -p "$(dirname "$ROUTE_LOCK_FILE")" 2>/dev/null || true
    exec 5>"$ROUTE_LOCK_FILE"
    flock -w 10 5 || { exec 5>&- 2>/dev/null || true; return 1; }
    ROUTE_LOCK_HELD=1
    return 0
}

route_lock_release() {
    [ "$ROUTE_LOCK_HELD" = "1" ] || return 0
    flock -u 5 2>/dev/null || true
    exec 5>&- 2>/dev/null || true
    ROUTE_LOCK_HELD=0
    return 0
}

led_enabled() {
    [ "$(uci -q get f50pro_keys.main.led_feedback || echo 1)" = "1" ]
}

LED_SAVED=""
led_read_trigger() {
    local raw
    raw="$(cat "/sys/class/leds/$1/trigger" 2>/dev/null || true)"
    printf '%s' "$raw" | sed -n 's/.*\[\([^]]*\)\].*/\1/p'
}

led_save() {
    LED_SAVED=""
    local l b tr
    for l in $LED_NODES; do
        b="$(cat "/sys/class/leds/$l/brightness" 2>/dev/null || echo 0)"
        tr="$(led_read_trigger "$l")"
        [ -n "$tr" ] || tr="none"
        LED_SAVED="$LED_SAVED $l=$b|$tr"
    done
}

led_all_off() {
    local l
    for l in $LED_NODES; do
        [ -w "/sys/class/leds/$l/brightness" ] || continue
        [ -w "/sys/class/leds/$l/trigger" ] && echo none > "/sys/class/leds/$l/trigger" 2>/dev/null || true
        echo 0 > "/sys/class/leds/$l/brightness" 2>/dev/null || true
    done
}

led_restore() {
    local item l rest b tr
    led_all_off
    for item in $LED_SAVED; do
        l="${item%%=*}"
        rest="${item#*=}"
        b="${rest%%|*}"
        tr="${rest#*|}"
        [ -w "/sys/class/leds/$l/trigger" ] && [ -n "$tr" ] && echo "$tr" > "/sys/class/leds/$l/trigger" 2>/dev/null || true
        [ -w "/sys/class/leds/$l/brightness" ] || continue
        echo "$b" > "/sys/class/leds/$l/brightness" 2>/dev/null || true
    done
    ubus send f50pro.led '{}' >/dev/null 2>&1 || true
}

led_color_nodes() {
    local bank="$1" color="$2"
    case "$bank:$color" in
        wifi:red)    printf '%s' "wifi_red" ;;
        wifi:green)  printf '%s' "wifi_green" ;;
        wifi:blue)   printf '%s' "wifi_blue" ;;
        wifi:yellow) printf '%s' "wifi_red wifi_green" ;;
        wifi:cyan)   printf '%s' "wifi_green wifi_blue" ;;
        wifi:purple) printf '%s' "wifi_red wifi_blue" ;;
        wifi:white)  printf '%s' "sc27xx:red" ;;
        net:red)     printf '%s' "net_red" ;;
        net:green)   printf '%s' "net_green" ;;
        net:blue)    printf '%s' "net_blue" ;;
        net:yellow)  printf '%s' "net_red net_green" ;;
        net:cyan)    printf '%s' "net_green net_blue" ;;
        net:purple)  printf '%s' "net_red net_blue" ;;
        net:white)   printf '%s' "sc27xx:green" ;;
        both:red)    printf '%s' "wifi_red net_red" ;;
        both:green)  printf '%s' "wifi_green net_green" ;;
        both:blue)   printf '%s' "wifi_blue net_blue" ;;
        both:yellow) printf '%s' "wifi_red wifi_green net_red net_green" ;;
        both:cyan)   printf '%s' "wifi_green wifi_blue net_green net_blue" ;;
        both:purple) printf '%s' "wifi_red wifi_blue net_red net_blue" ;;
        both:white)  printf '%s' "sc27xx:red sc27xx:green" ;;
        *)           printf '%s' "" ;;
    esac
}

led_node_on_val() {
    case "$1" in
        sc27xx:red)   uci -q get system.mu300_leds.wifi_brightness || echo 127 ;;
        sc27xx:green) uci -q get system.mu300_leds.signal_brightness || echo 255 ;;
        *)            echo 1 ;;
    esac
}

led_flash() {
    led_enabled || return 0
    local targets="$1" count="$2" on_us="$(( $3 * 1000 ))" off_us="$(( $4 * 1000 ))"
    [ -n "$targets" ] || return 0
    local i=0 l val
    mkdir -p /run 2>/dev/null || true
    (
        exec 8>"$LED_LOCK_FILE"
        flock -w 4 8 || exit 0
        trap 'led_restore; flock -u 8 2>/dev/null || true; exit 0' EXIT INT TERM
        led_save
        led_all_off
        while [ "$i" -lt "$count" ]; do
            for l in $targets; do
                if [ -w "/sys/class/leds/$l/brightness" ]; then
                    val="$(led_node_on_val "$l")"
                    echo "$val" > "/sys/class/leds/$l/brightness" 2>/dev/null || true
                fi
            done
            usleep "$on_us" 2>/dev/null || sleep 1
            for l in $targets; do
                [ -w "/sys/class/leds/$l/brightness" ] && echo 0 > "/sys/class/leds/$l/brightness" 2>/dev/null || true
            done
            i=$((i + 1))
            if [ "$i" -lt "$count" ]; then
                usleep "$off_us" 2>/dev/null || sleep 1
            fi
        done
    )
}

led_flash_color() {
    local bank="$1" color="$2" count="${3:-2}" on_ms="${4:-150}" off_ms="${5:-110}" nodes
    nodes="$(led_color_nodes "$bank" "$color")"
    [ -n "$nodes" ] || return 0
    led_flash "$nodes" "$count" "$on_ms" "$off_ms"
}

led_notify_refresh() {
    ubus send f50pro.led '{}' >/dev/null 2>&1 || true
}

led_solid_brief() {
    led_flash "$1" 1 "$2" 50
}

LED_ANIM_PID=""
LED_ANIM_START=0

led_bank_all_nodes() {
    case "$1" in
        wifi) printf '%s' "wifi_red wifi_green wifi_blue sc27xx:red" ;;
        net)  printf '%s' "net_red net_green net_blue sc27xx:green" ;;
        *)    printf '%s' "" ;;
    esac
}

led_bank_set() {
    local bank="$1" color="$2" all_n on_n l val
    all_n="$(led_bank_all_nodes "$bank")"
    [ -n "$all_n" ] || return 0
    for l in $all_n; do
        [ -w "/sys/class/leds/$l/brightness" ] || continue
        [ -w "/sys/class/leds/$l/trigger" ] && echo none > "/sys/class/leds/$l/trigger" 2>/dev/null || true
        echo 0 > "/sys/class/leds/$l/brightness" 2>/dev/null || true
    done
    [ "$color" = "off" ] && return 0
    on_n="$(led_color_nodes "$bank" "$color")"
    for l in $on_n; do
        if [ -w "/sys/class/leds/$l/brightness" ]; then
            val="$(led_node_on_val "$l")"
            echo "$val" > "/sys/class/leds/$l/brightness" 2>/dev/null || true
        fi
    done
}

led_bank_flash() {
    led_enabled || return 0
    local bank="$1" color="$2" count="${3:-1}" on_us="$(( ${4:-350} * 1000 ))" off_us="$(( ${5:-120} * 1000 ))" i=0
    mkdir -p /run 2>/dev/null || true
    (
        exec 8>"$LED_LOCK_FILE"
        flock -w 4 8 || exit 0
        trap 'flock -u 8 2>/dev/null || true; ubus send f50pro.led "{}" >/dev/null 2>&1 || true; exit 0' EXIT INT TERM
        while [ "$i" -lt "$count" ]; do
            led_bank_set "$bank" "$color"
            usleep "$on_us" 2>/dev/null || sleep 1
            led_bank_set "$bank" off
            i=$((i + 1))
            if [ "$i" -lt "$count" ]; then
                usleep "$off_us" 2>/dev/null || sleep 1
            fi
        done
    )
}

led_anim_sleep_ms() {
    usleep "$(( $1 * 1000 ))" 2>/dev/null || sleep 1
}

led_anim_start() {
    led_enabled || return 0
    led_anim_stop
    local bank="$1" pattern="$2" max_sec="${3:-35}"
    LED_ANIM_START="$(date +%s)"
    mkdir -p /run 2>/dev/null || true
    (
        exec 8>"$LED_LOCK_FILE"
        flock -w 3 8 || exit 0
        trap 'flock -u 8 2>/dev/null || true; ubus send f50pro.led "{}" >/dev/null 2>&1 || true; exit 0' EXIT INT TERM
        local start_ts now
        start_ts="$(date +%s)"
        while :; do
            now="$(date +%s)"
            [ $((now - start_ts)) -lt "$max_sec" ] || break
            case "$pattern" in
                alt_green_blue)
                    led_bank_set "$bank" green
                    led_anim_sleep_ms 550
                    led_bank_set "$bank" blue
                    led_anim_sleep_ms 550
                    ;;
                double_cyan)
                    led_bank_set "$bank" cyan
                    led_anim_sleep_ms 130
                    led_bank_set "$bank" off
                    led_anim_sleep_ms 110
                    led_bank_set "$bank" cyan
                    led_anim_sleep_ms 130
                    led_bank_set "$bank" off
                    led_anim_sleep_ms 520
                    ;;
                double_yellow)
                    led_bank_set "$bank" yellow
                    led_anim_sleep_ms 130
                    led_bank_set "$bank" off
                    led_anim_sleep_ms 110
                    led_bank_set "$bank" yellow
                    led_anim_sleep_ms 130
                    led_bank_set "$bank" off
                    led_anim_sleep_ms 520
                    ;;
                pulse_purple)
                    led_bank_set "$bank" purple
                    led_anim_sleep_ms 260
                    led_bank_set "$bank" off
                    led_anim_sleep_ms 200
                    ;;
                *)
                    break
                    ;;
            esac
        done
    ) </dev/null >/dev/null 2>&1 &
    LED_ANIM_PID=$!
}

led_anim_wait_min_sec() {
    local min_sec="${1:-2}" now elapsed
    [ -n "$LED_ANIM_PID" ] || return 0
    now="$(date +%s)"
    elapsed=$((now - ${LED_ANIM_START:-0}))
    if [ "$elapsed" -lt "$min_sec" ]; then
        sleep "$((min_sec - elapsed))"
    fi
}

led_anim_stop() {
    if [ -n "$LED_ANIM_PID" ]; then
        kill "$LED_ANIM_PID" 2>/dev/null || true
        wait "$LED_ANIM_PID" 2>/dev/null || true
        LED_ANIM_PID=""
    fi
    led_notify_refresh
}

# Physical card helpers
ensure_modem_radio_ready() {
    [ -e "$RUN/mu300-dual-radio-ready" ] && return 0
    local w=0
    while [ "$w" -lt 25 ]; do
        if [ -s "$RUN/mu300-at2/urc/stty_nr0.ready" ] && [ -s "$RUN/mu300-at5/urc/stty_nr3.ready" ]; then
            break
        fi
        w=$((w + 1))
        sleep 1
    done
    log_msg "radio-warmup: dual-radio not ready; invoking mobile-data radio-on (RF standby only, no PDP dial)"
    "$BIN/mobile-data" radio-on >/dev/null 2>&1 9>&- || true
    [ -e "$RUN/mu300-dual-radio-ready" ]
}

ensure_data_sim_actual_marker() {
    # Never fabricate /run/mu300-data-sim-actual onto a VoWiFi-protected slot.
    if [ ! -s "$RUN/mu300-data-sim-actual" ]; then
        local saved vw_slots s
        saved="$(uci -q get unisoc_modem.main.data_sim || true)"
        case "$saved" in
            0|1)
                vw_slots="$(get_vowifi_protected_slots)"
                for s in $vw_slots; do
                    [ "$s" = "$saved" ] && return 0
                done
                printf '%s\n' "$saved" > "$RUN/mu300-data-sim-actual" 2>/dev/null || true
                ;;
        esac
    fi
}

get_phys_status() {
    # Strictly read-only: NEVER mutates /run/mu300-data-sim-actual during status queries.
    "$BIN/mu300-physical-sim" status 2>/dev/null || echo '{}'
}

get_live_active_card() {
    # Strict live readback from mu300-physical-sim requiring ready=true and numeric active_card.
    local st ready ac
    st="$("$BIN/mu300-physical-sim" status 2>/dev/null || true)"
    ready="$(printf '%s' "$st" | jsonfilter -e '@.ready' 2>/dev/null || echo false)"
    [ "$ready" = "true" ] || return 0
    ac="$(printf '%s' "$st" | jsonfilter -e '@.active_card' 2>/dev/null || true)"
    case "$ac" in
        [0-9]|[0-9][0-9]) printf '%s' "$ac" ;;
    esac
}

get_active_card() {
    local ac
    ac="$(get_live_active_card)"
    if [ -n "$ac" ]; then
        printf '%s' "$ac"
        return 0
    fi
    return 0
}

card_label() {
    case "$1" in
        1) echo "内置SIM2(卡1)" ;;
        2) echo "内置SIM3(卡2)" ;;
        3) echo "外置SIM2(卡3)" ;;
        4) echo "外置SIM1(卡4)" ;;
        0) echo "内置SIM1(卡0)" ;;
        *) echo "卡$1" ;;
    esac
}

card_stack() {
    local board="$1" card="$2"
    . "$CARD_LIB"
    local m
    m="$(f50pro_card_map "$board" "$card" 2>/dev/null || true)"
    [ -n "$m" ] && echo "${m%% *}" || echo ""
}

get_vowifi_protected_slots() {
    # Return logical SIM slot(s) currently reserved by EITHER UCI config OR a live running
    # f50pro-vowifi daemon. Fail-closed: if /etc/config/f50pro_vowifi exists but is unreadable/
    # corrupt, protect BOTH stacks (0 1) rather than silently treating them as unprotected.
    local s0=0 s1=0
    if [ -e /etc/config/f50pro_vowifi ]; then
        if ! uci -q show f50pro_vowifi >/dev/null 2>&1; then
            log_msg "vowifi-guard: WARN /etc/config/f50pro_vowifi unreadable; failing closed (protecting slots 0 1)"
            printf '0 1'
            return 0
        fi
        if [ "$(uci -q get f50pro_vowifi.main.enabled 2>/dev/null || echo 0)" = "1" ]; then
            [ "$(uci -q get f50pro_vowifi.slot0.enabled 2>/dev/null || echo 0)" = "1" ] && s0=1
            [ "$(uci -q get f50pro_vowifi.slot1.enabled 2>/dev/null || echo 0)" = "1" ] && s1=1
        fi
    fi

    # Also protect any slot actively owned by a running f50pro-vowifi daemon
    # (scan /proc NUL-delimited argv directly — NEVER use `pgrep -f`, which matches
    # the enclosing `ucode -e` or `sh -c` process itself!).
    local live_slots=""
    live_slots="$(ucode -e '
import * as fs from "fs";
function is_daemon_cmd(raw) {
    if (!raw) return false;
    let argv = split(raw, "\x00");
    if (!length(argv) || !match(argv[0] || "", /(^|\/)f50pro-vowifi$/)) return false;
    return index(argv, "--daemon") >= 0;
}
function find_daemon_pid() {
    let rawPid = trim(fs.readfile("/run/f50pro-vowifi/daemon.pid") || "");
    if (match(rawPid, /^[0-9]+$/)) {
        if (is_daemon_cmd(fs.readfile("/proc/" + rawPid + "/cmdline") || "")) return int(rawPid);
    }
    for (let ent in (fs.lsdir("/proc") || [])) {
        if (!match(ent, /^[0-9]+$/)) continue;
        if (is_daemon_cmd(fs.readfile("/proc/" + ent + "/cmdline") || "")) return int(ent);
    }
    return 0;
}
if (find_daemon_pid() <= 0) exit(0);
let cfg = null;
try { cfg = json(fs.readfile("/run/f50pro-vowifi/config.json") || "null"); } catch(e) {}
if (!cfg || type(cfg.slots) != "array") { print("0 1"); exit(0); }
let out = [];
for (let sl in cfg.slots) {
    if (sl && sl.enabled && (sl.slot == 0 || sl.slot == 1)) push(out, "" + sl.slot);
}
print(join(" ", out));
' 2>/dev/null || true)"
    for ls in $live_slots; do
        [ "$ls" = "0" ] && s0=1
        [ "$ls" = "1" ] && s1=1
    done

    local out=""
    [ "$s0" = "1" ] && out="$out 0"
    [ "$s1" = "1" ] && out="$out 1"
    printf '%s' "${out# }"
}

is_vowifi_may_depend_on_wan() {
    # Fail-closed bearer guard: returns 0 (true = do NOT tear down WAN automatically) whenever
    # ANY VoWiFi slot is configured/running AND WAN is up, pending, or its ubus status is unknown.
    local vw_slots
    vw_slots="$(get_vowifi_protected_slots)"
    [ -n "$vw_slots" ] || return 1
    local wan_st wan_up wan_pending
    if ! wan_st="$(ubus -t 3 call network.interface.wan status 2>/dev/null)" || [ -z "$wan_st" ]; then
        return 0
    fi
    wan_up="$(printf '%s' "$wan_st" | jsonfilter -e '@.up' 2>/dev/null || echo unknown)"
    wan_pending="$(printf '%s' "$wan_st" | jsonfilter -e '@.pending' 2>/dev/null || echo false)"
    if [ "$wan_up" = "true" ] || [ "$wan_pending" = "true" ] || [ "$wan_up" = "unknown" ]; then
        return 0
    fi
    return 1
}

is_wwan_routable_now() {
    # Returns 0 ONLY if wwan repeater interface is currently up AND has a default route.
    local st up gw
    st="$(ubus -t 3 call network.interface.wwan status 2>/dev/null || true)"
    [ -n "$st" ] || return 1
    up="$(printf '%s' "$st" | jsonfilter -e '@.up' 2>/dev/null || echo false)"
    [ "$up" = "true" ] || return 1
    gw="$(get_wwan_gateway)"
    [ -n "$gw" ]
}

get_vowifi_active_cards() {
    local slots st s cid out=""
    slots="$(get_vowifi_protected_slots)"
    [ -n "$slots" ] || return 0
    st="$(get_phys_status)"
    for s in $slots; do
        cid="$(printf '%s' "$st" | jsonfilter -e "@.logical_cards[$s]" 2>/dev/null || true)"
        if [ -n "$cid" ] && [ "$cid" != "null" ]; then
            out="$out $cid"
        fi
    done
    printf '%s' "${out# }"
}

is_card_vowifi_protected() {
    local board="$1" card="$2" slots stack s
    slots="$(get_vowifi_protected_slots)"
    [ -n "$slots" ] || return 1
    if [ -z "$board" ] || [ -z "$card" ]; then
        return 0
    fi
    stack="$(card_stack "$board" "$card")"
    if [ -z "$stack" ]; then
        return 0
    fi
    for s in $slots; do
        [ "$stack" = "$s" ] && return 0
    done
    return 1
}

get_vowifi_protected_cards() {
    local board="$1" slots cards_str c out=""
    slots="$(get_vowifi_protected_slots)"
    [ -n "$slots" ] || return 0
    [ -n "$board" ] || return 0
    . "$CARD_LIB"
    cards_str="$(f50pro_cards "$board" 2>/dev/null || true)"
    for c in $cards_str; do
        if is_card_vowifi_protected "$board" "$c"; then
            out="$out $c"
        fi
    done
    printf '%s' "${out# }"
}

filter_non_vowifi_cards() {
    local board="$1" list="$2" c out=""
    for c in $list; do
        if is_card_vowifi_protected "$board" "$c"; then
            continue
        fi
        out="$out $c"
    done
    printf '%s' "${out# }"
}

safe_apply_data_card() {
    # Centralized fail-closed physical SIM switcher coordinated with VoWiFi cfg.lock
    # and verified by post-apply live readback.
    # Return codes: 0=ok & verified, 2=unknown board/map, 3=VoWiFi protected, 4=apply/readback failed.
    local board="$1" target="$2"
    (
        if [ -d /run/f50pro-vowifi ]; then
            exec 6>>"/run/f50pro-vowifi/cfg.lock"
            flock -w 5 6 || exit 4
        fi
        local stack actual_after apply_rc=0 apply_out=""
        if [ -z "$board" ] || [ -z "$target" ]; then
            flock -u 6 2>/dev/null || true
            exec 6>&- 2>/dev/null || true
            log_msg "safe-apply: refusing card switch (empty board='$board' or target='$target')"
            exit 2
        fi
        stack="$(card_stack "$board" "$target")"
        if [ -z "$stack" ]; then
            flock -u 6 2>/dev/null || true
            exec 6>&- 2>/dev/null || true
            log_msg "safe-apply: refusing card switch (unknown stack mapping for board=$board card=$target)"
            exit 2
        fi
        if is_card_vowifi_protected "$board" "$target"; then
            flock -u 6 2>/dev/null || true
            exec 6>&- 2>/dev/null || true
            log_msg "safe-apply: BLOCKED switch to VoWiFi-protected card $target (board=$board stack=$stack)"
            exit 3
        fi
        flock -u 6 2>/dev/null || true
        exec 6>&- 2>/dev/null || true
        exec 9>&- 2>/dev/null || true
        apply_out="$("$BIN/mu300-u30pro-sim" apply "$target" 2>&1)" || apply_rc=$?
        if [ "$apply_rc" -ne 0 ]; then
            apply_out="$(printf '%s' "$apply_out" | tr '\r\n' '  ' | head -c 160)"
            log_msg "safe-apply: physical apply helper failed for card $target (rc=$apply_rc err=${apply_out:-none})"
            exit 4
        fi
        actual_after="$(get_live_active_card)"
        if [ "$actual_after" != "$target" ]; then
            log_msg "safe-apply: WARN post-apply readback mismatch (want=$target actual=${actual_after:-empty})"
            exit 4
        fi
        if is_card_vowifi_protected "$board" "$actual_after"; then
            log_msg "safe-apply: CRITICAL post-apply landed on VoWiFi-protected card $actual_after"
            exit 3
        fi
        exit 0
    )
}

at_query_slot() {
    local slot="$1" cmd="$2" to="${3:-3}"
    . "$BIN/mu300-sim-env"
    mu300_sim_env "$slot" || return 1
    [ -p "$MU300_SIM_SHARED/cmd" ] || return 1
    mkdir -p /run 2>/dev/null || true
    (
        exec 7>>"$MODEM_LOCK_FILE.slot$slot"
        flock -w 15 7 || exit 75
        MU300_AT_DIR="$MU300_SIM_SHARED" MU300_AT_DAEMON_ONLY=1 "$BIN/mu300-at" -t "$to" "AT+SPACTCARD=$slot;${cmd#AT}" 2>/dev/null
    )
}

check_slot_valid() {
    # Returns:
    #   0: VALID:<plmn>
    #   1: definite invalid (no_sim, sim_locked, unregistered)
    #   2: transient/retryable (transport_err, sim_busy, at_err, searching)
    local slot="$1" max_wait="${2:-6}" min_unreg_wait="${3:-2}"
    local cpin rc=0 try=0 w=0 reg cops plmn unreg_streak=0
    while [ "$try" -lt 3 ]; do
        rc=0
        cpin="$(at_query_slot "$slot" 'AT+CPIN?' 3)" || rc=$?
        case "$cpin" in
            *'+CME ERROR: 14'*)
                try=$((try + 1))
                [ "$try" -lt 3 ] && sleep 1
                continue
                ;;
            *)
                break
                ;;
        esac
    done
    if [ "$rc" -ne 0 ] && [ -z "$cpin" ]; then
        echo "INVALID:transport_err"
        return 2
    fi
    case "$cpin" in
        *'+CPIN: READY'*) ;;
        *'+CPIN: SIM PIN'*|*'+CPIN: SIM PUK'*)
            echo "INVALID:sim_locked"
            return 1
            ;;
        *'+CME ERROR: 14'*)
            echo "INVALID:sim_busy"
            return 2
            ;;
        *'+CME ERROR: 10'*|*'+CME ERROR: 13'*|*'+CME ERROR: 15'*)
            echo "INVALID:no_sim"
            return 1
            ;;
        *'ERROR'*)
            echo "INVALID:at_err"
            return 2
            ;;
        *)
            echo "INVALID:transport_err"
            return 2
            ;;
    esac

    local transport_failures=0 saw_searching=0 saw_reg_error=0
    while [ "$w" -lt "$max_wait" ]; do
        rc=0
        reg="$(at_query_slot "$slot" 'AT+CEREG?;+C5GREG?;+CREG?' 3)" || rc=$?
        if [ "$rc" -ne 0 ] && [ -z "$reg" ]; then
            transport_failures=$((transport_failures + 1))
            unreg_streak=0
        elif printf '%s\n' "$reg" | grep -Eq '^\+(CEREG|C5GREG|CREG):[[:space:]]*[0-9]+,[15]([^0-9]|$)'; then
            cops="$(at_query_slot "$slot" 'AT+COPS?' 3 || true)"
            plmn="$(printf '%s\n' "$cops" | sed -n 's/.*"\([^"]*\)".*/\1/p' | head -n 1)"
            [ -n "$plmn" ] || plmn="registered"
            local spn_raw spn_hex
            spn_raw="$(at_query_slot "$slot" 'AT+CRSM=176,28486,0,0,17' 2 || true)"
            spn_hex="$(printf '%s\n' "$spn_raw" | sed -n 's/.*+CRSM:[[:space:]]*144,[[:space:]]*0,[[:space:]]*"\{0,1\}\([0-9A-Fa-f][0-9A-Fa-f]*\)"\{0,1\}.*/\1/p' | head -n 1)"
            if [ -n "$spn_hex" ]; then
                echo "VALID:$plmn|$spn_hex"
            else
                echo "VALID:$plmn"
            fi
            return 0
        else
            if printf '%s\n' "$reg" | grep -Eq '^\+(CEREG|C5GREG|CREG):[[:space:]]*[0-9]+,2([^0-9]|$)'; then
                saw_searching=1
                unreg_streak=0
            elif printf '%s\n' "$reg" | grep -Eq '^\+(CEREG|C5GREG|CREG):[[:space:]]*[0-9]+,0([^0-9]|$)'; then
                unreg_streak=$((unreg_streak + 1))
            else
                unreg_streak=0
            fi
            case "$reg" in
                *'ERROR'*) saw_reg_error=1; unreg_streak=0 ;;
            esac
            if [ "$rc" -ne 0 ]; then
                saw_reg_error=1
                unreg_streak=0
            fi
            # Consecutive clean 0,0 unregistered responses with zero searching -> fail fast
            if [ "$unreg_streak" -ge "$min_unreg_wait" ] && [ "$saw_searching" = "0" ] && [ "$saw_reg_error" = "0" ]; then
                break
            fi
        fi
        w=$((w + 1))
        [ "$w" -lt "$max_wait" ] && sleep 1
    done
    if [ "$saw_searching" = "1" ]; then
        echo "INVALID:searching"
        return 2
    fi
    if [ "$saw_reg_error" = "1" ] || [ "$transport_failures" -gt 0 ]; then
        echo "INVALID:transport_err"
        return 2
    fi
    echo "INVALID:unregistered"
    return 1
}

check_pair_slots_valid() {
    local max_wait="${1:-6}" out0="$2" out1="$3"
    local tmp_dir p0="" p1=""
    tmp_dir="$(umask 077 && mktemp -d "${KEYS_RUN_DIR:-/tmp}/pairchk.XXXXXX")" || {
        echo "INVALID:transport_err" > "$out0"
        echo "INVALID:transport_err" > "$out1"
        return 1
    }

    pair_cpin_slot() {
        local ps="$1" res_file="$2" cpin="" rc=0 try=0
        while [ "$try" -lt 3 ]; do
            rc=0
            cpin="$(at_query_slot "$ps" 'AT+CPIN?' 3)" || rc=$?
            case "$cpin" in
                *'+CME ERROR: 14'*)
                    try=$((try + 1))
                    [ "$try" -lt 3 ] && sleep 1
                    continue
                    ;;
                *) break ;;
            esac
        done
        if [ "$rc" -ne 0 ] && [ -z "$cpin" ]; then
            echo "INVALID:transport_err" > "$res_file"
            return
        fi
        case "$cpin" in
            *'+CPIN: READY'*) echo "READY" > "$res_file" ;;
            *'+CPIN: SIM PIN'*|*'+CPIN: SIM PUK'*) echo "INVALID:sim_locked" > "$res_file" ;;
            *'+CME ERROR: 14'*) echo "INVALID:sim_busy" > "$res_file" ;;
            *'+CME ERROR: 10'*|*'+CME ERROR: 13'*|*'+CME ERROR: 15'*) echo "INVALID:no_sim" > "$res_file" ;;
            *'ERROR'*) echo "INVALID:at_err" > "$res_file" ;;
            *) echo "INVALID:transport_err" > "$res_file" ;;
        esac
    }

    pair_cpin_slot 0 "$tmp_dir/r0" & p0=$!
    pair_cpin_slot 1 "$tmp_dir/r1" & p1=$!
    wait "$p0" || true
    wait "$p1" || true

    local r0 r1 pending0=0 pending1=0
    r0="$(cat "$tmp_dir/r0" 2>/dev/null || echo "INVALID:transport_err")"
    r1="$(cat "$tmp_dir/r1" 2>/dev/null || echo "INVALID:transport_err")"
    [ "$r0" = "READY" ] && pending0=1
    [ "$r1" = "READY" ] && pending1=1

    local w=0 rc0=0 rc1=0 reg0="" reg1="" cops="" plmn=""
    local tf0=0 sr0=0 re0=0 us0=0
    local tf1=0 sr1=0 re1=0 us1=0
    while [ "$w" -lt "$max_wait" ] && { [ "$pending0" = "1" ] || [ "$pending1" = "1" ]; }; do
        rm -f "$tmp_dir/reg0" "$tmp_dir/rc0" "$tmp_dir/reg1" "$tmp_dir/rc1"
        p0=""; p1=""
        if [ "$pending0" = "1" ]; then
            ( rc=0; at_query_slot 0 'AT+CEREG?;+C5GREG?;+CREG?' 3 > "$tmp_dir/reg0" || rc=$?; echo "$rc" > "$tmp_dir/rc0" ) & p0=$!
        fi
        if [ "$pending1" = "1" ]; then
            ( rc=0; at_query_slot 1 'AT+CEREG?;+C5GREG?;+CREG?' 3 > "$tmp_dir/reg1" || rc=$?; echo "$rc" > "$tmp_dir/rc1" ) & p1=$!
        fi
        [ -z "$p0" ] || wait "$p0" || true
        [ -z "$p1" ] || wait "$p1" || true

        if [ "$pending0" = "1" ]; then
            rc0="$(cat "$tmp_dir/rc0" 2>/dev/null || echo 1)"
            reg0="$(cat "$tmp_dir/reg0" 2>/dev/null || true)"
            if [ "$rc0" -ne 0 ] && [ -z "$reg0" ]; then
                tf0=$((tf0 + 1)); us0=0
            elif printf '%s\n' "$reg0" | grep -Eq '^\+(CEREG|C5GREG|CREG):[[:space:]]*[0-9]+,[15]([^0-9]|$)'; then
                cops="$(at_query_slot 0 'AT+COPS?' 3 || true)"
                plmn="$(printf '%s\n' "$cops" | sed -n 's/.*"\([^"]*\)".*/\1/p' | head -n 1)"
                [ -n "$plmn" ] || plmn="registered"
                local spn0_raw spn0_hex
                spn0_raw="$(at_query_slot 0 'AT+CRSM=176,28486,0,0,17' 2 || true)"
                spn0_hex="$(printf '%s\n' "$spn0_raw" | sed -n 's/.*+CRSM:[[:space:]]*144,[[:space:]]*0,[[:space:]]*"\{0,1\}\([0-9A-Fa-f][0-9A-Fa-f]*\)"\{0,1\}.*/\1/p' | head -n 1)"
                r0="VALID:${plmn}${spn0_hex:+|$spn0_hex}"
                pending0=0
            else
                if printf '%s\n' "$reg0" | grep -Eq '^\+(CEREG|C5GREG|CREG):[[:space:]]*[0-9]+,2([^0-9]|$)'; then
                    sr0=1; us0=0
                elif printf '%s\n' "$reg0" | grep -Eq '^\+(CEREG|C5GREG|CREG):[[:space:]]*[0-9]+,0([^0-9]|$)'; then
                    us0=$((us0 + 1))
                else
                    us0=0
                fi
                case "$reg0" in *'ERROR'*) re0=1; us0=0 ;; esac
                [ "$rc0" -ne 0 ] && { re0=1; us0=0; }
                if [ "$us0" -ge 6 ] && [ "$sr0" = "0" ] && [ "$re0" = "0" ]; then
                    r0="INVALID:unregistered"
                    pending0=0
                fi
            fi
        fi

        if [ "$pending1" = "1" ]; then
            rc1="$(cat "$tmp_dir/rc1" 2>/dev/null || echo 1)"
            reg1="$(cat "$tmp_dir/reg1" 2>/dev/null || true)"
            if [ "$rc1" -ne 0 ] && [ -z "$reg1" ]; then
                tf1=$((tf1 + 1)); us1=0
            elif printf '%s\n' "$reg1" | grep -Eq '^\+(CEREG|C5GREG|CREG):[[:space:]]*[0-9]+,[15]([^0-9]|$)'; then
                cops="$(at_query_slot 1 'AT+COPS?' 3 || true)"
                plmn="$(printf '%s\n' "$cops" | sed -n 's/.*"\([^"]*\)".*/\1/p' | head -n 1)"
                [ -n "$plmn" ] || plmn="registered"
                local spn1_raw spn1_hex
                spn1_raw="$(at_query_slot 1 'AT+CRSM=176,28486,0,0,17' 2 || true)"
                spn1_hex="$(printf '%s\n' "$spn1_raw" | sed -n 's/.*+CRSM:[[:space:]]*144,[[:space:]]*0,[[:space:]]*"\{0,1\}\([0-9A-Fa-f][0-9A-Fa-f]*\)"\{0,1\}.*/\1/p' | head -n 1)"
                r1="VALID:${plmn}${spn1_hex:+|$spn1_hex}"
                pending1=0
            else
                if printf '%s\n' "$reg1" | grep -Eq '^\+(CEREG|C5GREG|CREG):[[:space:]]*[0-9]+,2([^0-9]|$)'; then
                    sr1=1; us1=0
                elif printf '%s\n' "$reg1" | grep -Eq '^\+(CEREG|C5GREG|CREG):[[:space:]]*[0-9]+,0([^0-9]|$)'; then
                    us1=$((us1 + 1))
                else
                    us1=0
                fi
                case "$reg1" in *'ERROR'*) re1=1; us1=0 ;; esac
                [ "$rc1" -ne 0 ] && { re1=1; us1=0; }
                if [ "$us1" -ge 6 ] && [ "$sr1" = "0" ] && [ "$re1" = "0" ]; then
                    r1="INVALID:unregistered"
                    pending1=0
                fi
            fi
        fi

        [ "$pending0" = "1" ] || [ "$pending1" = "1" ] || break
        w=$((w + 1))
        [ "$w" -lt "$max_wait" ] && sleep 1
    done

    if [ "$r0" = "READY" ]; then
        if [ "$sr0" = "1" ]; then r0="INVALID:searching"
        elif [ "$re0" = "1" ] || [ "$tf0" -gt 0 ]; then r0="INVALID:transport_err"
        else r0="INVALID:unregistered"; fi
    fi
    if [ "$r1" = "READY" ]; then
        if [ "$sr1" = "1" ]; then r1="INVALID:searching"
        elif [ "$re1" = "1" ] || [ "$tf1" -gt 0 ]; then r1="INVALID:transport_err"
        else r1="INVALID:unregistered"; fi
    fi

    printf '%s\n' "$r0" > "$out0"
    printf '%s\n' "$r1" > "$out1"
    rm -rf "$tmp_dir"
    return 0
}

check_active_data_card_status() {
    local max_wait="${1:-4}" st board active stack res rc=0
    st="$(get_phys_status)"
    board="$(printf '%s' "$st" | jsonfilter -e '@.board_id' 2>/dev/null || true)"
    active="$(get_live_active_card)"
    if [ -z "$board" ] || [ -z "$active" ]; then
        if [ -z "$active" ] && [ -e "$RUN/mu300/f50pro-switch-incomplete" ]; then
            echo "INVALID:switch_incomplete"
        else
            echo "INVALID:unknown_map"
        fi
        return 2
    fi
    if is_card_vowifi_protected "$board" "$active"; then
        echo "INVALID:vowifi_protected"
        return 1
    fi
    stack="$(card_stack "$board" "$active")"
    if [ -z "$stack" ]; then
        echo "INVALID:unknown_map"
        return 2
    fi
    if [ -x "$BIN/mu300-radio-allowed" ] && ! "$BIN/mu300-radio-allowed" "$stack" >/dev/null 2>&1; then
        echo "INVALID:radio_disabled"
        return 1
    fi
    res="$(check_slot_valid "$stack" "$max_wait")" || rc=$?
    printf '%s\n' "$res"
    return "$rc"
}

is_slot_roaming_blocked() {
    local slot="$1" allow reg
    case "$slot" in 0|1) ;; *) return 1 ;; esac
    allow="$(uci -q get "unisoc_modem.main.allow_roaming${slot}" 2>/dev/null || echo 0)"
    [ "$allow" = "1" ] && return 1
    reg="$(at_query_slot "$slot" 'AT+CEREG?;+C5GREG?;+CREG?' 3 || true)"
    if printf '%s\n' "$reg" | grep -Eq '^\+(CEREG|C5GREG|CREG):[[:space:]]*[0-9]+,1([^0-9]|$)'; then
        return 1
    fi
    if printf '%s\n' "$reg" | grep -Eq '^\+(CEREG|C5GREG|CREG):[[:space:]]*[0-9]+,5([^0-9]|$)'; then
        return 0
    fi
    return 1
}

is_slot_quota_blocked() {
    # Per-SIM billing-cycle cutoff from the optional traffic-stats addon (read-only,
    # zero AT). Exit 9 = over quota with auto cutoff; absent tool = never blocked.
    local slot="$1" rc=0 tool="${MU300_QUOTA_TOOL:-/usr/libexec/unisoc-modem/quota}"
    case "$slot" in 0|1) ;; *) return 1 ;; esac
    [ -x "$tool" ] || return 1
    "$tool" check "$slot" >/dev/null 2>&1 || rc=$?
    [ "$rc" = 9 ]
}

suspend_wan_for_quota() {
    # A bearer still up after selecting an over-quota card belongs to the previous card
    # (stale device). Tear it down via QUOTA_EXCEEDED + available:false, which keeps
    # autostart so mu300-network-recovery resumes it once the quota is lifted. Fall back
    # to ifdown only if netifd refuses the availability change. Never switches SIM.
    local caller="$1" slot="$2" wan_st wan_up
    wan_st="$(ubus -t 3 call network.interface.wan status 2>/dev/null || true)"
    wan_up="$(printf '%s' "$wan_st" | jsonfilter -e '@.up' 2>/dev/null || echo false)"
    [ "$wan_up" = "true" ] || return 0
    log_msg "$caller: wan still up after selecting over-quota slot $slot; suspending stale bearer (QUOTA_EXCEEDED)"
    printf '%s\n' "$slot" > /run/mu300cell-wan.registration-wait 2>/dev/null || true
    ubus -t 3 call network.interface.wan notify_proto '{"action":3,"error":["QUOTA_EXCEEDED"]}' >/dev/null 2>&1 || true
    if ! ubus -t 3 call network.interface.wan notify_proto '{"action":5,"available":false}' >/dev/null 2>&1; then
        log_msg "$caller: WARN netifd availability change failed; forcing ifdown wan"
        ifdown wan >/dev/null 2>&1 9>&- || true
    fi
}

is_active_data_card_valid_now() {
    local res
    res="$(check_active_data_card_status 4 || true)"
    case "$res" in VALID:*) return 0 ;; *) return 1 ;; esac
}

is_active_card_valid_now() {
    is_active_data_card_valid_now
}

cmd_probe_sims() {
    # Optional arg: --safe runs strictly in-place whenever VoWiFi may depend on up/pending WAN.
    local safe_only=0
    [ "${1:-}" = "--safe" ] && safe_only=1

    ensure_modem_radio_ready || true
    local st board orig_card orig_route0 orig_route1 cards_str wan_st was_wan_up was_wan_pending was_wan_autostart
    st="$(get_phys_status)"
    board="$(printf '%s' "$st" | jsonfilter -e '@.board_id' 2>/dev/null || true)"
    orig_card="$(get_live_active_card)"
    orig_route0="$(printf '%s' "$st" | jsonfilter -e '@.logical_cards[0]' 2>/dev/null || true)"
    orig_route1="$(printf '%s' "$st" | jsonfilter -e '@.logical_cards[1]' 2>/dev/null || true)"
    case "$orig_route0" in [0-4]) ;; *) orig_route0="" ;; esac
    case "$orig_route1" in [0-4]) ;; *) orig_route1="" ;; esac
    if [ -z "$board" ]; then
        log_msg "probe-sims: board_id unavailable"
        echo '{"ok":0,"error":"board_unavailable"}'
        return 1
    fi

    . "$CARD_LIB"
    cards_str="$(f50pro_cards "$board" 2>/dev/null || true)"
    [ -n "$cards_str" ] || { echo '{"ok":0,"error":"no_cards_layout"}'; return 1; }

    local order="" c eligible_list="" eligible_count=0 stack vw_prot_now orig_data_slot peer_mounted=""
    orig_data_slot="$(uci -q get unisoc_modem.main.data_sim 2>/dev/null || true)"
    case "$orig_data_slot" in 0|1) ;; *) orig_data_slot="$(card_stack "$board" "$orig_card" 2>/dev/null || echo 0)" ;; esac
    vw_prot_now="$(get_vowifi_protected_cards "$board")"
    append_order_unique() {
        local _card="${1:-}"
        [ -n "$_card" ] || return 0
        case " $order " in
            *" $_card "*) return 0 ;;
        esac
        order="$order $_card"
    }
    # 1. Mounted cards FIRST (orig_card + peer mounted card) -> zero mux switch / zero WAN drop!
    append_order_unique "$orig_card"
    for c in "$orig_route0" "$orig_route1"; do
        if [ -n "$c" ] && [ "$c" != "$orig_card" ]; then
            [ -n "$peer_mounted" ] || peer_mounted="$c"
            append_order_unique "$c"
        fi
    done
    # 2. Non-active-slot unmounted cards NEXT (tested via f50pro-card-pair without dropping active WAN!)
    for c in $cards_str; do
        [ "$c" = "$orig_card" ] && continue
        [ "$c" = "$peer_mounted" ] && continue
        stack="$(card_stack "$board" "$c")"
        if [ "$stack" != "$orig_data_slot" ]; then
            append_order_unique "$c"
        fi
    done
    # 3. Active-slot unmounted card(s) LAST (minimizes WAN interruption duration)
    for c in $cards_str; do
        append_order_unique "$c"
    done
    order="${order# }"
    for c in $order; do
        stack="$(card_stack "$board" "$c")"
        if [ -n "$stack" ] && ! is_card_vowifi_protected "$board" "$c"; then
            eligible_list="$eligible_list $c"
            eligible_count=$((eligible_count + 1))
        fi
    done
    eligible_list="${eligible_list# }"

    local need_mux_switch=1
    if [ "$eligible_count" -eq 0 ]; then
        need_mux_switch=0
    elif [ "$eligible_count" -eq 1 ] && [ "$eligible_list" = "$orig_card" ]; then
        need_mux_switch=0
    elif [ "$safe_only" = "1" ] && is_vowifi_may_depend_on_wan; then
        log_msg "probe-sims: --safe mode with VoWiFi configured/active on WAN; probing active card in-place without WAN teardown"
        need_mux_switch=0
    fi

    log_msg "probe-sims: starting scan board=$board cards=[$cards_str] eligible=[$eligible_list] orig_card=${orig_card:-none} need_mux_switch=$need_mux_switch safe_only=$safe_only"

    ensure_keys_run_dir || { echo '{"ok":0,"error":"run_dir_unavailable"}'; return 1; }
    local results_tmp
    results_tmp="$(umask 077 && mktemp "$KEYS_RUN_DIR/probe.XXXXXX")" || { echo '{"ok":0,"error":"mktemp_failed"}'; return 1; }

    local PROBE_STARTED_AT step_idx=0
    PROBE_STARTED_AT="$(date +%s)"
    write_probe_state 1 "probing" 0 "$eligible_count" "" "$orig_card" "$orig_route0" "$orig_route1"

    # Capture live runtime WAN state (up, pending, autostart) rather than static UCI auto.
    wan_st="$(ubus -t 3 call network.interface.wan status 2>/dev/null || echo '{}')"
    was_wan_up="$(printf '%s' "$wan_st" | jsonfilter -e '@.up' 2>/dev/null || echo false)"
    was_wan_pending="$(printf '%s' "$wan_st" | jsonfilter -e '@.pending' 2>/dev/null || echo false)"
    was_wan_autostart="$(printf '%s' "$wan_st" | jsonfilter -e '@.autostart' 2>/dev/null || echo false)"
    local probe_wan_paused=0 probe_restored=0 probe_restore_failed=0 probe_skip_wan_up=0 probe_final_card=""
    local probe_radio_boosted=0 orig_dsds orig_r0_rf="" orig_r1_rf="" orig_rf_line=""
    orig_dsds="$(uci -q get unisoc_modem.main.dual_standby 2>/dev/null || echo 0)"
    [ "$orig_dsds" = "1" ] || orig_dsds=0
    orig_rf_line="$(cat /etc/mu300/sim-radio 2>/dev/null || true)"
    case "$orig_rf_line" in
        [01]' '[01])
            orig_r0_rf="${orig_rf_line% *}"
            orig_r1_rf="${orig_rf_line#* }"
            ;;
    esac

    ensure_slot_rf_for_probe() {
        local s="$1" cur_cfun=""
        [ -x "$BIN/mu300-sim-radio" ] || return 0
        # VoWiFi keeps its slot RF off on purpose (no roaming data); a probe must never re-enable it.
        case " $(get_vowifi_protected_slots) " in
            *" $s "*)
                log_msg "probe-sims: slot $s reserved by VoWiFi; leaving its cellular RF off"
                return 0
                ;;
        esac
        cur_cfun="$(at_query_slot "$s" 'AT+CFUN?' 3 2>/dev/null | sed -n 's/^+CFUN: *\([0124]\)$/\1/p' | head -n 1 || true)"
        [ "$cur_cfun" = "1" ] && return 0
        probe_radio_boosted=1
        if [ "$orig_dsds" != "1" ]; then
            "$BIN/mu300-sim-radio" dsds 1 >/dev/null 2>&1 || true
        fi
        "$BIN/mu300-sim-radio" apply "$s" 1 >/dev/null 2>&1 || true
    }

    restore_probe_state() {
        [ "$probe_restored" = "1" ] && { rm -f "$PROBE_STATE_FILE"; return 0; }
        write_probe_state 1 "restoring" "${eligible_count:-0}" "${eligible_count:-0}" "${probe_final_card:-$orig_card}" "$orig_card" "$orig_route0" "$orig_route1"
        local restore_ok=1
        local restore_target="${probe_final_card:-$orig_card}"
        local cur_now cur_st cur_r0 cur_r1 want_r0 want_r1 restore_stack="" pair_err=""
        if [ -e "$RUN/mu300/f50pro-switch-incomplete" ] && [ ! -d "$RUN/unisoc-data-sim-switch" ]; then
            log_msg "probe-sims: detected stale f50pro-switch-incomplete during restore; reconciling via radio-on"
            "$BIN/mobile-data" radio-on >/dev/null 2>&1 9>&- || true
        fi
        # On dual-slot F50 Pro, restore both slots cleanly in a SINGLE f50pro-card-pair transaction without mutating data_sim!
        if [ -n "$orig_route0" ] && [ -n "$orig_route1" ] && [ -x "$BIN/f50pro-card-pair" ]; then
            cur_st="$(get_phys_status)"
            cur_r0="$(printf '%s' "$cur_st" | jsonfilter -e '@.logical_cards[0]' 2>/dev/null || true)"
            cur_r1="$(printf '%s' "$cur_st" | jsonfilter -e '@.logical_cards[1]' 2>/dev/null || true)"
            [ -n "$restore_target" ] && restore_stack="$(card_stack "$board" "$restore_target")"
            want_r0="$orig_route0"
            want_r1="$orig_route1"
            if [ "$restore_stack" = "0" ] && [ -n "$restore_target" ]; then
                want_r0="$restore_target"
            elif [ "$restore_stack" = "1" ] && [ -n "$restore_target" ]; then
                want_r1="$restore_target"
            fi
            if { [ "$cur_r0" != "$want_r0" ] || [ "$cur_r1" != "$want_r1" ]; } &&
               ! is_card_vowifi_protected "$board" "$want_r0" &&
               ! is_card_vowifi_protected "$board" "$want_r1"; then
                if ! pair_err="$("$BIN/f50pro-card-pair" apply "$want_r0" "$want_r1" 2>&1)"; then
                    pair_err="$(printf '%s' "$pair_err" | tr '\r\n' '  ' | head -c 160)"
                    log_msg "probe-sims: ERROR restore pair ($want_r0,$want_r1) failed (cur=$cur_r0,$cur_r1 err=${pair_err:-none})"
                    restore_ok=0
                fi
            fi
            cur_now="$(get_live_active_card)"
            if [ -n "$restore_target" ] && [ "$cur_now" != "$restore_target" ] && ! is_card_vowifi_protected "$board" "$restore_target"; then
                if ! safe_apply_data_card "$board" "$restore_target"; then
                    log_msg "probe-sims: ERROR restore card $restore_target failed"
                    restore_ok=0
                fi
            fi
        else
            cur_now="$(get_live_active_card)"
            if [ -n "$restore_target" ] && [ "$cur_now" != "$restore_target" ]; then
                if ! is_card_vowifi_protected "$board" "$restore_target"; then
                    if ! safe_apply_data_card "$board" "$restore_target"; then
                        log_msg "probe-sims: ERROR restore card $restore_target failed"
                        restore_ok=0
                    fi
                else
                    log_msg "probe-sims: skipping restore of VoWiFi-protected card $restore_target"
                fi
            fi
        fi
        # Restore temporary DSDS/RF boost on non-active slots
        if [ "$probe_radio_boosted" = "1" ] && [ -x "$BIN/mu300-sim-radio" ]; then
            if [ "$orig_dsds" != "1" ]; then
                if ! "$BIN/mu300-sim-radio" dsds 0 >/dev/null 2>&1 9>&-; then
                    sleep 1
                    "$BIN/mu300-sim-radio" dsds 0 >/dev/null 2>&1 9>&- || \
                        log_msg "probe-sims: WARN failed to restore dual_standby=0"
                fi
            else
                if [ -n "$orig_r0_rf" ] && ! "$BIN/mu300-sim-radio" apply 0 "$orig_r0_rf" >/dev/null 2>&1 9>&-; then
                    sleep 1
                    "$BIN/mu300-sim-radio" apply 0 "$orig_r0_rf" >/dev/null 2>&1 9>&- || \
                        log_msg "probe-sims: WARN failed to restore slot0 rf=$orig_r0_rf"
                fi
                if [ -n "$orig_r1_rf" ] && ! "$BIN/mu300-sim-radio" apply 1 "$orig_r1_rf" >/dev/null 2>&1 9>&-; then
                    sleep 1
                    "$BIN/mu300-sim-radio" apply 1 "$orig_r1_rf" >/dev/null 2>&1 9>&- || \
                        log_msg "probe-sims: WARN failed to restore slot1 rf=$orig_r1_rf"
                fi
            fi
        fi
        # Strictly verify the intended restore_target is active & eligible BEFORE raising WAN!
        cur_now="$(get_live_active_card)"
        if [ "$probe_wan_paused" = "1" ] && [ "$probe_skip_wan_up" != "1" ]; then
            if [ "$was_wan_up" = "true" ] || [ "$was_wan_pending" = "true" ] || [ "$was_wan_autostart" = "true" ]; then
                if [ -n "$restore_target" ] && [ "$cur_now" = "$restore_target" ] && ! is_card_vowifi_protected "$board" "$cur_now"; then
                    if ! ifup wan >/dev/null 2>&1 9>&-; then
                        log_msg "probe-sims: ERROR ifup wan failed during restore (card=$cur_now)"
                        restore_ok=0
                    fi
                else
                    log_msg "probe-sims: refusing ifup wan (want=${restore_target:-none} actual=${cur_now:-none})"
                    restore_ok=0
                fi
            fi
        fi
        rm -f "$results_tmp" "$PROBE_STATE_FILE"
        if [ "$restore_ok" = "1" ]; then
            probe_restored=1
            probe_restore_failed=0
        else
            probe_restore_failed=1
        fi
    }
    trap 'restore_probe_state; release_lock' EXIT
    trap 'restore_probe_state; release_lock; exit 143' INT TERM

    local cur_phys cur_r0 cur_r1 tgt_r0 tgt_r1 need_switch=0
    local stage_err=0
    stage_line() {
        printf '%s\n' "$1" >> "$results_tmp" || stage_err=1
    }

    local apply_rc res reason valid_list="" first_valid="" vowifi_active_cards had_transient=0 had_conclusive=0 had_deferred=0 had_apply_failed=0 batch_pair_disabled=0
    local orig_transient=0 handled_cards="" pair_c="" pair_stack="" c0="" c1="" pair_res0="" pair_res1="" wwait=0 wan_chk="" pair_err=""
    record_probe_result() {
        local rc_card="$1" rc_res="$2" rc_payload="" rc_reason="" rc_spn_hex=""
        case "$rc_res" in
            VALID:*)
                had_conclusive=1
                rc_payload="${rc_res#VALID:}"
                rc_reason="${rc_payload%%|*}"
                [ "$rc_payload" != "$rc_reason" ] && rc_spn_hex="${rc_payload#*|}"
                stage_line "$rc_card|1|ok|$rc_reason|$rc_spn_hex"
                valid_list="$valid_list $rc_card"
                [ -n "$first_valid" ] || first_valid="$rc_card"
                log_msg "probe-sims: card $rc_card VALID (operator=$rc_reason)"
                ;;
            INVALID:transport_err|INVALID:sim_busy|INVALID:at_err|INVALID:searching)
                had_transient=1
                [ "$rc_card" != "$orig_card" ] || orig_transient=1
                rc_reason="${rc_res#INVALID:}"
                stage_line "$rc_card|0|$rc_reason|"
                log_msg "probe-sims: card $rc_card TRANSIENT ($rc_reason)"
                ;;
            *)
                had_conclusive=1
                rc_reason="${rc_res#INVALID:}"
                stage_line "$rc_card|0|$rc_reason|"
                log_msg "probe-sims: card $rc_card INVALID ($rc_reason)"
                ;;
        esac
    }
    vowifi_active_cards="$(get_vowifi_active_cards)"
    for c in $order; do
        case " $handled_cards " in
            *" $c "*) continue ;;
        esac
        stack="$(card_stack "$board" "$c")"
        if [ -z "$stack" ]; then
            stage_line "$c|0|bad_map|"
            continue
        fi
        if is_card_vowifi_protected "$board" "$c"; then
            case " $vowifi_active_cards " in
                *" $c "*)
                    stage_line "$c|0|vowifi_reserved|VoWiFi"
                    log_msg "probe-sims: skipping card $c ($(card_label "$c"), stack=$stack): active VoWiFi SIM"
                    ;;
                *)
                    stage_line "$c|0|vowifi_mux_locked|"
                    log_msg "probe-sims: skipping card $c ($(card_label "$c"), stack=$stack): shares mux with VoWiFi SIM"
                    ;;
            esac
            continue
        fi
        if [ "$need_mux_switch" = "0" ] && [ "$c" != "$orig_card" ]; then
            had_deferred=1
            stage_line "$c|0|deferred_bearer_active|"
            log_msg "probe-sims: deferring non-active card $c to avoid interrupting live VoWiFi bearer"
            continue
        fi

        # Fast path on dual-slot F50 Pro: when switching to an unmounted card AND an unmounted eligible peer
        # exists on the opposite stack (neither VoWiFi-protected), batch-switch both mux lines in ONE shared
        # settle cycle and check both stacks concurrently!
        pair_c=""
        if [ "$batch_pair_disabled" = "0" ] && [ "$need_mux_switch" = "1" ] && [ -n "$orig_route0" ] && [ -n "$orig_route1" ] && [ -x "$BIN/f50pro-card-pair" ]; then
            cur_phys="$(get_phys_status)"
            cur_r0="$(printf '%s' "$cur_phys" | jsonfilter -e '@.logical_cards[0]' 2>/dev/null || true)"
            cur_r1="$(printf '%s' "$cur_phys" | jsonfilter -e '@.logical_cards[1]' 2>/dev/null || true)"
            if { [ "$stack" = "0" ] && [ "$cur_r0" != "$c" ]; } || { [ "$stack" = "1" ] && [ "$cur_r1" != "$c" ]; }; then
                for cand in $order; do
                    [ "$cand" = "$c" ] && continue
                    case " $handled_cards " in *" $cand "*) continue ;; esac
                    pair_stack="$(card_stack "$board" "$cand")"
                    [ -n "$pair_stack" ] && [ "$pair_stack" != "$stack" ] || continue
                    is_card_vowifi_protected "$board" "$cand" && continue
                    if { [ "$pair_stack" = "0" ] && [ "$cur_r0" != "$cand" ]; } || { [ "$pair_stack" = "1" ] && [ "$cur_r1" != "$cand" ]; }; then
                        pair_c="$cand"
                        break
                    fi
                done
            fi
        fi

        if [ -n "$pair_c" ]; then
            if [ "$stack" = "0" ]; then c0="$c"; c1="$pair_c"; else c0="$pair_c"; c1="$c"; fi
            write_probe_state 1 "probing" "$((step_idx + 1))" "$eligible_count" "$c" "$orig_card" "$orig_route0" "$orig_route1"
            log_msg "probe-sims: batch-testing dual-mux pair card $c0 (stack=0) + card $c1 (stack=1)"
            if [ "$probe_wan_paused" = "0" ]; then
                probe_wan_paused=1
                if ! ifdown wan >/dev/null 2>&1 9>&-; then
                    log_msg "probe-sims: WARN ifdown wan failed before dual-slot batch mux; aborting disruptive probe"
                    restore_probe_state
                    trap 'release_lock' EXIT
                    trap 'release_lock; exit 143' INT TERM
                    echo '{"ok":0,"error":"wan_pause_failed"}'
                    return 1
                fi
                wwait=0
                while [ "$wwait" -lt 5 ]; do
                    wan_chk="$(ubus -t 2 call network.interface.wan status 2>/dev/null | jsonfilter -e '@.up' 2>/dev/null || echo false)"
                    [ "$wan_chk" = "false" ] && break
                    sleep 0.2 2>/dev/null || sleep 1
                    wwait=$((wwait + 1))
                done
            fi
            apply_rc=0
            pair_err=""
            pair_err="$("$BIN/f50pro-card-pair" apply "$c0" "$c1" 2>&1)" || apply_rc=$?
            if [ "$apply_rc" -ne 0 ]; then
                pair_err="$(printf '%s' "$pair_err" | tr '\r\n' '  ' | head -c 160)"
                log_msg "probe-sims: batch pair ($c0,$c1) failed (rc=$apply_rc err=${pair_err:-none}); falling back to single-slot probes"
                if [ -e "$RUN/mu300/f50pro-switch-incomplete" ] && [ ! -d "$RUN/unisoc-data-sim-switch" ]; then
                    "$BIN/mobile-data" radio-on >/dev/null 2>&1 9>&- || true
                fi
                batch_pair_disabled=1
            else
                step_idx=$((step_idx + 2))
                ensure_slot_rf_for_probe 0
                ensure_slot_rf_for_probe 1
                pair_res0="$KEYS_RUN_DIR/.pair_res0.$$"
                pair_res1="$KEYS_RUN_DIR/.pair_res1.$$"
                rm -f "$pair_res0" "$pair_res1"
                check_pair_slots_valid 18 "$pair_res0" "$pair_res1" || true
                res="$(cat "$pair_res0" 2>/dev/null || echo "INVALID:transport_err")"
                record_probe_result "$c0" "$res"
                res="$(cat "$pair_res1" 2>/dev/null || echo "INVALID:transport_err")"
                record_probe_result "$c1" "$res"
                rm -f "$pair_res0" "$pair_res1"
                handled_cards="$handled_cards $c $pair_c"
                continue
            fi
        fi

        step_idx=$((step_idx + 1))
        write_probe_state 1 "probing" "$step_idx" "$eligible_count" "$c" "$orig_card" "$orig_route0" "$orig_route1"
        log_msg "probe-sims: testing card $c ($(card_label "$c"), stack=$stack)"
        apply_rc=0
        if [ -n "$orig_route0" ] && [ -n "$orig_route1" ] && [ -x "$BIN/f50pro-card-pair" ]; then
            cur_phys="$(get_phys_status)"
            cur_r0="$(printf '%s' "$cur_phys" | jsonfilter -e '@.logical_cards[0]' 2>/dev/null || true)"
            cur_r1="$(printf '%s' "$cur_phys" | jsonfilter -e '@.logical_cards[1]' 2>/dev/null || true)"
            tgt_r0="${cur_r0:-$orig_route0}"
            tgt_r1="${cur_r1:-$orig_route1}"
            need_switch=0
            if [ "$stack" = "0" ] && [ "$cur_r0" != "$c" ]; then
                tgt_r0="$c"
                need_switch=1
            elif [ "$stack" = "1" ] && [ "$cur_r1" != "$c" ]; then
                tgt_r1="$c"
                need_switch=1
            fi
            if [ "$need_switch" = "1" ]; then
                if is_card_vowifi_protected "$board" "$tgt_r0" || is_card_vowifi_protected "$board" "$tgt_r1"; then
                    apply_rc=3
                else
                    # Pause WAN ONLY when physically mutating the active data slot!
                    if [ "$stack" = "$orig_data_slot" ] && [ "$probe_wan_paused" = "0" ]; then
                        probe_wan_paused=1
                        if ! ifdown wan >/dev/null 2>&1 9>&-; then
                            log_msg "probe-sims: WARN ifdown wan failed before active-slot mux; aborting disruptive probe"
                            restore_probe_state
                            trap 'release_lock' EXIT
                            trap 'release_lock; exit 143' INT TERM
                            echo '{"ok":0,"error":"wan_pause_failed"}'
                            return 1
                        fi
                        wwait=0
                        while [ "$wwait" -lt 5 ]; do
                            wan_chk="$(ubus -t 2 call network.interface.wan status 2>/dev/null | jsonfilter -e '@.up' 2>/dev/null || echo false)"
                            [ "$wan_chk" = "false" ] && break
                            sleep 0.2 2>/dev/null || sleep 1
                            wwait=$((wwait + 1))
                        done
                    fi
                    pair_err=""
                    pair_err="$("$BIN/f50pro-card-pair" apply "$tgt_r0" "$tgt_r1" 2>&1)" || apply_rc=$?
                fi
            fi
        else
            if [ "$c" != "$orig_card" ] || [ "$(get_live_active_card)" != "$c" ]; then
                if [ "$probe_wan_paused" = "0" ]; then
                    probe_wan_paused=1
                    ifdown wan >/dev/null 2>&1 9>&- || true
                    sleep 1
                fi
                safe_apply_data_card "$board" "$c" || apply_rc=$?
            fi
        fi
        if [ "$apply_rc" -ne 0 ]; then
            pair_err="$(printf '%s' "$pair_err" | tr '\r\n' '  ' | head -c 160)"
            case "$apply_rc" in
                3) stage_line "$c|0|vowifi_mux_locked|" ;;
                2) stage_line "$c|0|bad_map|" ;;
                *)
                    had_apply_failed=1
                    stage_line "$c|0|apply_failed|"
                    if [ -e "$RUN/mu300/f50pro-switch-incomplete" ] && [ ! -d "$RUN/unisoc-data-sim-switch" ]; then
                        "$BIN/mobile-data" radio-on >/dev/null 2>&1 9>&- || true
                    fi
                    ;;
            esac
            handled_cards="$handled_cards $c"
            log_msg "probe-sims: card $c skipped/failed (switch rc=$apply_rc err=${pair_err:-none})"
            continue
        fi
        ensure_slot_rf_for_probe "$stack"
        # A sleeping standby radio may still be registering after six reads.
        # Only the explicit scan waits longer. Keep standby policy unchanged.
        res="$(check_slot_valid "$stack" 18 6 || true)"
        record_probe_result "$c" "$res"
        handled_cards="$handled_cards $c"
    done

    if [ "$orig_transient" = 1 ] && [ -n "$orig_card" ] && ! is_card_vowifi_protected "$board" "$orig_card"; then
        # A search timeout alone is no reason to change the selected uplink.
        probe_final_card="$orig_card"
    elif [ -n "$first_valid" ]; then
        case " $valid_list " in
            *" $orig_card "*) probe_final_card="$orig_card" ;;
            *) probe_final_card="$first_valid" ;;
        esac
    elif [ -n "$orig_card" ] && ! is_card_vowifi_protected "$board" "$orig_card"; then
        probe_final_card="$orig_card"
    else
        probe_final_card=""
    fi

    if [ -z "$first_valid" ]; then
        if [ "$had_transient" = "1" ] || [ "$had_apply_failed" = "1" ] || [ "$safe_only" = "1" ]; then
            log_msg "probe-sims: transient/apply-failed/safe-only scan had 0 confirmed SIMs; preserving data mode"
        elif is_wwan_routable_now && [ "$was_wan_up" != "true" ] && [ "$was_wan_pending" != "true" ]; then
            log_msg "probe-sims: 0 valid non-VoWiFi SIMs and repeater routable; enforcing wifi_only mode"
            probe_skip_wan_up=1
            apply_data_mode_internal "wifi_only" || log_msg "probe-sims: WARN wifi_only fallback failed"
        else
            log_msg "probe-sims: 0 valid non-VoWiFi SIMs; keeping current mode to avoid stranding"
        fi
    fi

    # Never publish a fake empty cache when ALL tested non-protected cards failed!
    local skip_cache_write=0
    if [ "$stage_err" != "0" ]; then
        skip_cache_write=1
    elif [ "$had_conclusive" = "0" ] && { [ "$had_transient" = "1" ] || [ "$had_apply_failed" = "1" ]; }; then
        skip_cache_write=1
    fi

    local state_json="" write_rc=0
    state_json="$(ucode -e '
import * as fs from "fs";
let board = int(ARGV[0]);
let raw = fs.readfile(ARGV[1]);
if (raw == null) exit(2);
let out_path = ARGV[2];
let prot_raw = trim(ARGV[3] || "");
let skip_write = (ARGV[4] == "1");
let expected_raw = trim(ARGV[5] || "");
let is_partial = (ARGV[6] == "1");

let expected = [];
for (let tok in split(expected_raw, /[[:space:]]+/)) {
    if (match(tok, /^[0-9]+$/)) push(expected, "" + int(tok));
}
let prot = [];
let prot_set = {};
for (let tok in split(prot_raw, /[[:space:]]+/)) {
    if (match(tok, /^[0-9]+$/)) { let v = int(tok); push(prot, v); prot_set["" + v] = true; }
}
sort(prot, (a, b) => a - b);

// Load previous same-board cache so deferred/transient cards preserve prior conclusive observations.
let prev = null;
try { prev = json(fs.readfile(out_path) || "null"); } catch(e) {}
let prev_details = (prev && int(prev.board_id) == board && type(prev.details) == "object") ? prev.details : {};

let details = {};
let seen = {};
let transient_set = { searching: true, transport_err: true, sim_busy: true, at_err: true, apply_failed: true, deferred_bearer_active: true };
function decode_spn_hex(raw_hex) {
    let h = trim(raw_hex || "");
    if (length(h) < 4 || !match(h, /^([0-9A-Fa-f]{2})+$/)) return "";
    let ch = split(h, "");
    let hm = { "0": 0, "1": 1, "2": 2, "3": 3, "4": 4, "5": 5, "6": 6, "7": 7, "8": 8, "9": 9,
               "A": 10, "B": 11, "C": 12, "D": 13, "E": 14, "F": 15,
               "a": 10, "b": 11, "c": 12, "d": 13, "e": 14, "f": 15 };
    let enc = "\"";
    if (hm[ch[2]] == 8 && hm[ch[3]] == 0) {
        for (let i = 4; i + 4 <= length(ch); i += 4) {
            let hi = hm[ch[i]] * 16 + hm[ch[i + 1]];
            let lo = hm[ch[i + 2]] * 16 + hm[ch[i + 3]];
            if (hi == 255 && lo == 255) break;
            enc += "\\u" + ch[i] + ch[i + 1] + ch[i + 2] + ch[i + 3];
        }
    } else {
        for (let i = 2; i + 2 <= length(ch); i += 2) {
            let b = hm[ch[i]] * 16 + hm[ch[i + 1]];
            if (b == 255) break;
            if (b >= 32 && b <= 126) enc += "\\u00" + ch[i] + ch[i + 1];
        }
    }
    if (enc == "\"") return "";
    try { return trim(json(enc + "\"")); } catch (e) { return ""; }
}
for (let line in split(raw, "\n")) {
    if (!length(trim(line))) continue;
    let p = split(line, "|");
    let cid = int(p[0]);
    let key = "" + cid;
    let ok = (p[1] == "1");
    let status = p[2] || "";
    if (!ok && transient_set[status]) is_partial = true;
    let op = p[3] || "";
    let spn = decode_spn_hex(p[4] || "");
    seen[key] = true;
    if (!ok && transient_set[status] && !prot_set[key] && prev_details[key] && prev_details[key].valid === true) {
        // Preserve prior conclusive valid observation for deferred/transient card while noting partial scan.
        let prev_it = { card: cid, valid: true, last_probe: status, status: prev_details[key].status || "ok", operator: prev_details[key].operator || "", deferred: (status == "deferred_bearer_active") };
        if (prev_details[key].spn) prev_it.spn = prev_details[key].spn;
        details[key] = prev_it;
    } else {
        let item = { card: cid, valid: ok, status: status, operator: op };
        if (spn) item.spn = spn;
        details[key] = item;
    }
}
for (let ek in expected) {
    if (!seen[ek]) exit(3); // Incomplete staging file — abort publish!
}
let valid = [];
for (let k, it in details) {
    if (it && it.valid && !prot_set[k]) push(valid, int(it.card));
}
sort(valid, (a, b) => a - b);
let payload = {
    board_id: board,
    checked_at: time(),
    partial: is_partial,
    valid_cards: valid,
    vowifi_protected_cards: prot,
    details: details
};
let body = sprintf("%J\n", payload);
if (!skip_write) {
    let pid = int(fs.readlink("/proc/self") || "0");
    let tmp = sprintf("%s.%d.%d.tmp", out_path, pid, time());
    let fh = fs.open(tmp, "wx", 0600);
    if (!fh) exit(4);
    let n = fh.write(body);
    let ok = (n == length(body)) && fh.flush();
    fh.close();
    if (!ok) { fs.unlink(tmp); exit(4); }
    if (!fs.rename(tmp, out_path)) { fs.unlink(tmp); exit(4); }
}
print(body);
' "$board" "$results_tmp" "$STATE_FILE" "$vw_prot_now" "$skip_cache_write" "$cards_str" "$([ "$had_deferred" = "1" ] || [ "$had_transient" = "1" ] && echo 1 || echo 0)")" || write_rc=$?

    restore_probe_state
    trap 'release_lock' EXIT
    trap 'release_lock; exit 143' INT TERM

    if [ "$stage_err" != "0" ] || [ "$write_rc" -ne 0 ] || [ "$probe_restore_failed" = "1" ]; then
        log_msg "probe-sims: ERROR stage_err=$stage_err write_rc=$write_rc restore_failed=$probe_restore_failed"
        echo '{"ok":0,"error":"probe_or_restore_failed"}'
        return 1
    fi
    printf '%s\n' "$state_json"
    return 0
}

read_cached_valid_cards() {
    [ -f "$STATE_FILE" ] || return 1
    local force_partial="${1:-0}" st cur_board cur_prot allow_partial=0
    st="$(get_phys_status)"
    cur_board="$(printf '%s' "$st" | jsonfilter -e '@.board_id' 2>/dev/null || true)"
    [ -n "$cur_board" ] || return 1
    cur_prot="$(get_vowifi_protected_cards "$cur_board")"
    if [ "$force_partial" = "1" ] || is_vowifi_may_depend_on_wan; then
        allow_partial=1
    fi
    ucode -e '
import * as fs from "fs";
let d = null;
try { d = json(fs.readfile(ARGV[0]) || "null"); } catch(e) {}
if (!d || ("" + d.board_id) != ARGV[1] || type(d.valid_cards) != "array") exit(1);
// Invalidate legacy caches lacking vowifi_protected_cards metadata.
if (type(d.vowifi_protected_cards) != "array") exit(1);
if (d.partial === true && ARGV[3] != "1") exit(1);
let age = time() - int(d.checked_at || 0);
if (age < 0 || age > 86400) exit(1);
let cur_set = {};
for (let tok in split(trim(ARGV[2] || ""), /[[:space:]]+/)) {
    if (match(tok, /^[0-9]+$/)) cur_set[tok] = true;
}
for (let old_c in d.vowifi_protected_cards) {
    if (!cur_set["" + old_c]) exit(1);
}
let verified = [];
for (let cid in d.valid_cards) {
    let detail = d.details?.["" + cid];
    if (type(cid) != "int" || cid < 1 || cid > 4 || index(verified,cid) >= 0) continue;
    if (detail?.valid !== true || detail.card != cid || detail.status != "ok") continue;
    if (cur_set["" + cid] || index(d.vowifi_protected_cards,cid) >= 0) continue;
    push(verified,cid);
}
print(join(" ", verified));
' "$STATE_FILE" "$cur_board" "$cur_prot" "$allow_partial" 2>/dev/null
}

count_words() {
    set -- $1
    echo "$#"
}

get_valid_cards_list() {
    local list="" st board cur_act vw_slots
    st="$(get_phys_status)"
    board="$(printf '%s' "$st" | jsonfilter -e '@.board_id' 2>/dev/null || true)"
    vw_slots="$(get_vowifi_protected_slots)"
    if [ -z "$board" ] && [ -n "$vw_slots" ]; then
        echo ""
        return 0
    fi
    if list="$(read_cached_valid_cards 2>/dev/null)"; then
        [ -n "$board" ] && list="$(filter_non_vowifi_cards "$board" "$list")"
        echo "$list"
        return 0
    fi
    if is_active_data_card_valid_now; then
        cur_act="$(get_active_card)"
        if [ -n "$cur_act" ] && ! is_card_vowifi_protected "$board" "$cur_act"; then
            echo "$cur_act"
            return 0
        fi
    fi
    echo ""
    return 0
}

get_current_data_mode() {
    local saved=""
    [ -f "$MODE_FILE" ] && saved="$(cat "$MODE_FILE" 2>/dev/null || true)"
    case "$saved" in
        wifi_only|cell_only) echo "$saved"; return 0 ;;
    esac
    local wan_dis wan_auto wwan_def wan_met wwan_met
    wan_dis="$(uci -q get network.wan.disabled || echo 0)"
    wan_auto="$(uci -q get network.wan.auto || echo 1)"
    wwan_def="$(uci -q get network.wwan.defaultroute || echo 1)"
    wan_met="$(uci -q get network.wan.metric || echo 10)"
    wwan_met="$(uci -q get network.wwan.metric || echo 40)"
    if [ "$wan_dis" = "1" ] || [ "$wan_auto" = "0" ]; then
        echo "wifi_only"
        return 0
    fi
    if [ "$wwan_def" = "0" ]; then
        echo "cell_only"
        return 0
    fi
    if [ "$wwan_met" -lt "$wan_met" ] 2>/dev/null; then
        echo "wifi_first"
    else
        echo "cell_first"
    fi
}

get_wwan_gateway() {
    local gw
    gw="$(ubus -t 3 call network.interface.wwan status 2>/dev/null | ucode -e '
import * as fs from "fs";
let d = null;
try { d = json(fs.stdin.read("all") || "null"); } catch(e) {}
for (let arr in [d?.route, d?.inactive?.route]) {
    if (type(arr) == "array") {
        for (let r in arr) {
            if (r.target == "0.0.0.0" && r.mask == 0 && r.nexthop && r.nexthop != "0.0.0.0") {
                print(r.nexthop);
                exit(0);
            }
        }
    }
}
' 2>/dev/null || true)"
    [ -n "$gw" ] || gw="$(cat /tmp/run/f50pro-wwan-gw 2>/dev/null || true)"
    printf '%s' "$gw"
}

read_sim_qos_snapshot() {
    # Read live negotiated SIM QoS (dl/ul Mbps) & RAT (nr/lte) safely with ZERO eval and CSV-safe AT parsing
    local slot active_card dash_raw parsed dl ul rat bw cgeqos cgeqos_parsed
    slot="$(cat "$RUN/mu300-data-sim-actual" 2>/dev/null || uci -q get unisoc_modem.main.data_sim || echo 1)"
    case "$slot" in 0|1) ;; *) slot=1 ;; esac
    active_card="$(get_active_card)"
    case "$active_card" in [0-9]|[0-9][0-9]) ;; *) active_card="null" ;; esac

    dl=0; ul=0; rat="unknown"; bw=0
    dash_raw="$(ubus -t 3 call mu300dash status "{\"slot\":\"$slot\"}" 2>/dev/null || true)"
    if [ -n "$dash_raw" ]; then
        parsed="$(printf '%s' "$dash_raw" | ucode -e '
import * as fs from "fs";
let d = null;
try { d = json(fs.stdin.read("all") || "null"); } catch(e) {}
let c = d?.cell || {};
let q = c.qos || {};
let dl = int(q.dl || 0); if (dl < 0) dl = 0;
let ul = int(q.ul || 0); if (ul < 0) ul = 0;
let src = lc("" + (c.sig_src || ""));
let rat = "unknown";
if (src == "nr" || src == "5g" || c.reg5g?.stat == 1 || c.reg5g?.stat == 5) rat = "nr";
else if (src == "lte" || src == "4g" || c.reg?.stat == 1 || c.reg?.stat == 5) rat = "lte";
let bw = int(c.nr?.bw_mhz || c.sig?.bw_mhz || 0); if (bw < 0) bw = 0;
printf("%d %d %s %d\n", dl, ul, rat, bw);
' 2>/dev/null || true)"
        if [ -n "$parsed" ]; then
            read -r dl ul rat bw <<EOF
$parsed
EOF
        fi
    fi

    case "$rat" in nr|lte) ;; *) rat="unknown" ;; esac
    case "$dl" in ''|*[!0-9]*) dl=0 ;; esac
    case "$ul" in ''|*[!0-9]*) ul=0 ;; esac
    case "$bw" in ''|*[!0-9]*) bw=0 ;; esac

    # Fallback: check /run/mu300-registration for 5G NR / LTE registration
    if [ "$rat" = "unknown" ]; then
        local nr_st lte_st
        nr_st="$(jsonfilter -i "$RUN/mu300-registration/slot${slot}-nr.json" -e '@.stat' 2>/dev/null || echo 0)"
        lte_st="$(jsonfilter -i "$RUN/mu300-registration/slot${slot}.json" -e '@.stat' 2>/dev/null || echo 0)"
        case "$nr_st" in 1|5) rat="nr" ;; *)
            case "$lte_st" in 1|5) rat="lte" ;; esac
            ;;
        esac
    fi

    # Fallback: query AT+CGEQOSRDP directly preserving empty comma-separated GBR/MBR fields
    if [ "$dl" -eq 0 ]; then
        cgeqos="$(at_query_slot "$slot" 'AT+CGEQOSRDP' 3 || true)"
        if printf '%s' "$cgeqos" | grep -q '+CGEQOSRDP:'; then
            cgeqos_parsed="$(printf '%s\n' "$cgeqos" | sed -n 's/.*+CGEQOSRDP:[[:space:]]*//p' | awk -F',' '
                {
                    # 3GPP TS 27.007: cid(1),qci(2),dl_gbr(3),ul_gbr(4),dl_mbr(5),ul_mbr(6),dl_ambr(7),ul_ambr(8)
                    gsub(/[^0-9]/, "", $1);
                    gsub(/[^0-9]/, "", $5); gsub(/[^0-9]/, "", $6);
                    gsub(/[^0-9]/, "", $7); gsub(/[^0-9]/, "", $8);
                    d = $7 + 0; u = $8 + 0;
                    if (d == 0) { d = $5 + 0; u = $6 + 0; }
                    if ($1 == 1 && d > 0) { best_d = d; best_u = u; found1 = 1; }
                    if (!found1 && d > best_d) { best_d = d; best_u = u; }
                }
                END {
                    if (best_d > 0) printf "%d %d\n", int(best_d/1000), int(best_u/1000);
                }
            ' 2>/dev/null || true)"
            if [ -n "$cgeqos_parsed" ]; then
                read -r dl ul <<EOF
$cgeqos_parsed
EOF
            fi
        fi
    fi

    # Determine adaptive Wi-Fi profile for SIM mode (validated against country regulatory table)
    local pref profile_band profile_ht profile_ch cc ch_list ch_width
    pref="$(uci -q get f50pro_keys.main.cell_wifi_profile || echo auto)"
    cc="$(uci -q get wireless.radio0.country || echo CN)"
    profile_band="5g"; profile_ht="HE80"; profile_ch=""; ch_list=""; ch_width="80"

    if [ -r /opt/mu300/lib/wifi-channels.sh ]; then
        . /opt/mu300/lib/wifi-channels.sh
        ch_list="$(wifi_ap5_channels "$cc" 2>/dev/null || true)"
        if wifi_ap5_allowed "$cc" 149 && [ "$(wifi_ap5_width "$cc" 149)" = "80" ]; then
            profile_ch="149"; ch_width="80"
        else
            profile_ch="$(wifi_ap5_default "$cc" 2>/dev/null || true)"
            [ -n "$profile_ch" ] && ch_width="$(wifi_ap5_width "$cc" "$profile_ch" 2>/dev/null || echo 20)"
        fi
    fi

    case "$pref" in
        5g_he80)
            if [ -n "$profile_ch" ]; then profile_band="5g"; profile_ht="HE${ch_width}"; else profile_band="2g"; profile_ht="HE40"; profile_ch="auto"; fi
            ;;
        5g_vht80)
            if [ -n "$profile_ch" ]; then profile_band="5g"; profile_ht="VHT${ch_width}"; else profile_band="2g"; profile_ht="HE40"; profile_ch="auto"; fi
            ;;
        2g_he40)  profile_band="2g"; profile_ht="HE40"; profile_ch="auto" ;;
        2g_he20)  profile_band="2g"; profile_ht="HE20"; profile_ch="auto" ;;
        *)
            pref="auto"
            if [ -z "$profile_ch" ]; then
                profile_band="2g"; profile_ht="HE40"; profile_ch="auto"
            elif [ "$rat" = "nr" ] || [ "$dl" -ge 150 ] || [ "$dl" -eq 0 ]; then
                profile_band="5g"; profile_ht="HE${ch_width}"
            else
                profile_band="2g"; profile_ht="HE40"; profile_ch="auto"
            fi
            ;;
    esac

    mkdir -p /tmp/run 2>/dev/null || true
    ucode -e '
import * as fs from "fs";
let payload = {
    card: (ARGV[0] == "null") ? null : int(ARGV[0]),
    slot: int(ARGV[1]),
    rat: ARGV[2],
    dl_mbps: int(ARGV[3]),
    ul_mbps: int(ARGV[4]),
    bw_mhz: int(ARGV[5]),
    pref: ARGV[6],
    wifi_band: ARGV[7],
    wifi_htmode: ARGV[8],
    wifi_channel: ARGV[9],
    updated: time()
};
fs.writefile(ARGV[10] + ".tmp", sprintf("%J\n", payload));
fs.rename(ARGV[10] + ".tmp", ARGV[10]);
' "$active_card" "$slot" "$rat" "$dl" "$ul" "$bw" "$pref" "$profile_band" "$profile_ht" "$profile_ch" "$QOS_FILE" 2>/dev/null || true

    CELL_WIFI_BAND="$profile_band"
    CELL_WIFI_HTMODE="$profile_ht"
    CELL_WIFI_CHANNEL="$profile_ch"
    CELL_WIFI_CHANNELS="$ch_list"
    CELL_QOS_DL="$dl"
    CELL_QOS_UL="$ul"
    CELL_QOS_RAT="$rat"
}

WIFI_RELOAD_PENDING=0

_trigger_wifi_profile_reload() {
    local label="$1"
    if [ "${F50PRO_ASYNC_WIFI_RELOAD:-0}" = "1" ]; then
        WIFI_RELOAD_PENDING=1
        setsid /bin/sh -c 'sleep 1; if /usr/libexec/f50pro-wifi-repeater.sh trigger_reload >/dev/null 2>&1 || wifi reload >/dev/null 2>&1; then logger -t f50pro-keys "wifi-reload[$1]: async reload completed"; else logger -t f50pro-keys "wifi-reload[$1]: ERROR async reload failed"; fi' _ "$label" </dev/null >/dev/null 2>&1 9>&- &
        return 0
    fi
    if ! /usr/libexec/f50pro-wifi-repeater.sh trigger_reload >/dev/null 2>&1 9>&- && ! wifi reload >/dev/null 2>&1 9>&-; then
        log_msg "wifi-profile[$label]: ERROR synchronous wifi reload failed"
        LAST_MODE_ERR_CODE="wifi_reload_failed"
        LAST_MODE_ERR_MSG="无线配置重载失败，请检查无线状态后重试"
        return 1
    fi
    return 0
}

apply_cell_wifi_profile() {
    # Profile A (SIM Mode): Dedicated high-speed AP, completely decoupled from repeater STA!
    # Preserves saved wireless.wwan_sta SSID/key/band intact, only sets wwan_sta.disabled='1'.
    if [ "${1:-}" != "--reuse-qos" ]; then
        read_sim_qos_snapshot
    fi

    local cur_band cur_ht cur_ch cur_sta_dis cur_rdis cur_apdis need_reload=0
    cur_band="$(uci -q get wireless.radio0.band || true)"
    cur_ht="$(uci -q get wireless.radio0.htmode || true)"
    cur_ch="$(uci -q get wireless.radio0.channel || true)"
    cur_rdis="$(uci -q get wireless.radio0.disabled || echo 0)"
    cur_apdis="$(uci -q get wireless.default_radio0.disabled || echo 0)"
    cur_sta_dis="$(uci -q get wireless.wwan_sta.disabled || echo 0)"

    if [ "$cur_sta_dis" != "1" ] || [ "$cur_rdis" = "1" ] || [ "$cur_apdis" = "1" ] || \
       [ "$cur_band" != "$CELL_WIFI_BAND" ] || [ "$cur_ht" != "$CELL_WIFI_HTMODE" ] || [ "$cur_ch" != "$CELL_WIFI_CHANNEL" ]; then
        need_reload=1
    fi
    if iw dev phy0-sta0 info >/dev/null 2>&1 || ! iw dev phy0-ap0 info >/dev/null 2>&1; then
        need_reload=1
    fi

    uci set wireless.radio0.disabled='0'
    uci set wireless.radio0.band="$CELL_WIFI_BAND"
    uci set wireless.radio0.channel="$CELL_WIFI_CHANNEL"
    uci set wireless.radio0.htmode="$CELL_WIFI_HTMODE"
    if [ "$CELL_WIFI_BAND" = "5g" ]; then
        [ -n "$CELL_WIFI_CHANNELS" ] && uci set wireless.radio0.channels="$CELL_WIFI_CHANNELS"
        uci set wireless.radio0.acs_exclude_dfs='1'
    else
        uci -q delete wireless.radio0.channels || true
        uci -q delete wireless.radio0.acs_exclude_dfs || true
    fi
    if uci -q get wireless.wwan_sta >/dev/null 2>&1; then
        uci set wireless.wwan_sta.disabled='1'
    fi
    uci set wireless.default_radio0.disabled='0'
    uci commit wireless

    if [ "$need_reload" = "1" ]; then
        log_msg "wifi-profile[cell_only]: applying dedicated AP (${CELL_WIFI_BAND}/${CELL_WIFI_HTMODE}/ch=${CELL_WIFI_CHANNEL}, SIM rat=${CELL_QOS_RAT} qos=${CELL_QOS_DL}/${CELL_QOS_UL}Mbps)"
        _trigger_wifi_profile_reload "cell_only" || return 1
    fi
}

apply_repeater_wifi_profile() {
    # Profile B (Wi-Fi Repeater Mode): Restore saved repeater STA band/SSID with Wi-Fi 6 enabled
    local sta_ssid rep_band rep_ht cur_band cur_ht cur_ch cur_sta_dis cur_rdis cur_apdis need_reload=0 cc ch_list
    sta_ssid="$(uci -q get wireless.wwan_sta.ssid || true)"
    [ -n "$sta_ssid" ] || return 0

    rep_band="$(uci -q get wireless.wwan_sta.f50pro_band || echo 2g)"
    if [ "$rep_band" = "5g" ]; then
        rep_ht="HE80"
    else
        rep_ht="HE20"
    fi

    cur_band="$(uci -q get wireless.radio0.band || true)"
    cur_ht="$(uci -q get wireless.radio0.htmode || true)"
    cur_ch="$(uci -q get wireless.radio0.channel || true)"
    cur_rdis="$(uci -q get wireless.radio0.disabled || echo 0)"
    cur_apdis="$(uci -q get wireless.default_radio0.disabled || echo 0)"
    cur_sta_dis="$(uci -q get wireless.wwan_sta.disabled || echo 0)"

    if [ "$cur_sta_dis" != "0" ] || [ "$cur_rdis" = "1" ] || [ "$cur_apdis" = "1" ] || \
       [ "$cur_band" != "$rep_band" ] || [ "$cur_ht" != "$rep_ht" ] || [ "$cur_ch" != "auto" ]; then
        need_reload=1
    fi
    if ! iw dev phy0-sta0 info >/dev/null 2>&1; then
        need_reload=1
    fi

    uci set wireless.radio0.disabled='0'
    uci set wireless.radio0.band="$rep_band"
    uci set wireless.radio0.channel='auto'
    uci set wireless.radio0.htmode="$rep_ht"
    if [ "$rep_band" = "5g" ]; then
        cc="$(uci -q get wireless.radio0.country || echo CN)"
        if [ -r /opt/mu300/lib/wifi-channels.sh ]; then
            . /opt/mu300/lib/wifi-channels.sh
            ch_list="$(wifi_ap5_channels "$cc" 2>/dev/null || true)"
            [ -n "$ch_list" ] && uci set wireless.radio0.channels="$ch_list"
        fi
        uci set wireless.radio0.acs_exclude_dfs='1'
    else
        uci -q delete wireless.radio0.channels || true
        uci -q delete wireless.radio0.acs_exclude_dfs || true
    fi
    uci set wireless.wwan_sta.disabled='0'
    uci set wireless.default_radio0.disabled='0'
    uci commit wireless

    if [ "$need_reload" = "1" ]; then
        log_msg "wifi-profile[wifi_only]: restoring repeater profile (${rep_band}/${rep_ht}, ssid=${sta_ssid})"
        _trigger_wifi_profile_reload "wifi_only" || return 1
    fi
}

read_switch_policy() {
    local sw_mode="" sleep_sec=""
    if [ -f "$POLICY_FILE" ]; then
        sw_mode="$(awk -F= '$1=="UPLINK_SWITCH_MODE"{print $2; exit}' "$POLICY_FILE" 2>/dev/null || true)"
        sleep_sec="$(awk -F= '$1=="OLD_LINK_SLEEP_SEC"{print $2; exit}' "$POLICY_FILE" 2>/dev/null || true)"
    fi
    case "$sw_mode" in
        seamless|exclusive_5g) UPLINK_SWITCH_MODE="$sw_mode" ;;
        *) UPLINK_SWITCH_MODE="seamless" ;;
    esac
    case "$sleep_sec" in
        -1|[0-9]|[0-9][0-9]|[0-9][0-9][0-9]|[0-9][0-9][0-9][0-9])
            if [ "$sleep_sec" -gt 3600 ] 2>/dev/null; then
                OLD_LINK_SLEEP_SEC="3600"
            else
                OLD_LINK_SLEEP_SEC="$sleep_sec"
            fi
            ;;
        *) OLD_LINK_SLEEP_SEC="120" ;;
    esac
}

bump_uplink_gen() {
    local gen gen_dir gen_tmp
    gen="$(date +%s 2>/dev/null || echo 0)-$$"
    gen_dir="$(dirname "$UPLINK_GEN_FILE")"
    gen_tmp="${UPLINK_GEN_FILE}.tmp.$$"
    mkdir -p "$gen_dir" 2>/dev/null || return 1
    if ! printf '%s\n' "$gen" > "$gen_tmp" 2>/dev/null || ! mv -f "$gen_tmp" "$UPLINK_GEN_FILE" 2>/dev/null; then
        rm -f "$gen_tmp" 2>/dev/null || true
        return 1
    fi
    printf '%s' "$gen"
}

apply_uplink_guard() {
    local mode="${1:-clear}"
    command -v nft >/dev/null 2>&1 || return 1
    case "$mode" in
        wifi_only)
            nft -f - >/dev/null 2>&1 <<'EOF'
table inet f50pro_uplink_guard
delete table inet f50pro_uplink_guard
table inet f50pro_uplink_guard {
    chain forward {
        type filter hook forward priority -5; policy accept;
        oifname "sipa_eth*" meta l4proto tcp reject with tcp reset
        oifname "sipa_eth*" drop
        iifname "sipa_eth*" drop
    }
    chain output {
        type filter hook output priority -5; policy accept;
        oifname "sipa_eth*" udp sport 546 udp dport 547 accept
        oifname "sipa_eth*" icmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert } accept
        oifname "sipa_eth*" meta l4proto tcp reject with tcp reset
        oifname "sipa_eth*" drop
    }
}
EOF
            ;;
        cell_only)
            nft -f - >/dev/null 2>&1 <<'EOF'
table inet f50pro_uplink_guard
delete table inet f50pro_uplink_guard
table inet f50pro_uplink_guard {
    chain forward {
        type filter hook forward priority -5; policy accept;
        oifname "phy0-sta0" meta l4proto tcp reject with tcp reset
        oifname "phy0-sta0" drop
        iifname "phy0-sta0" drop
    }
    chain output {
        type filter hook output priority -5; policy accept;
        oifname "phy0-sta0" udp sport 68 udp dport 67 accept
        oifname "phy0-sta0" udp sport 546 udp dport 547 accept
        oifname "phy0-sta0" icmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert } accept
        oifname "phy0-sta0" meta l4proto tcp reject with tcp reset
        oifname "phy0-sta0" drop
    }
}
EOF
            ;;
        wifi_pre_cell)
            # Pre-bringup phase: keep LAN forward blocked on cellular while letting modem/netifd finish dial + RA cleanly
            nft -f - >/dev/null 2>&1 <<'EOF' || true
table inet f50pro_uplink_guard
delete table inet f50pro_uplink_guard
table inet f50pro_uplink_guard {
    chain forward {
        type filter hook forward priority -5; policy accept;
        oifname "sipa_eth*" meta l4proto tcp reject with tcp reset
        oifname "sipa_eth*" drop
        iifname "sipa_eth*" drop
    }
}
EOF
            ;;
        cell_pre_wifi)
            # Pre-bringup phase: keep LAN forward blocked on Wi-Fi STA while letting DHCP/ARP bring wwan up cleanly
            nft -f - >/dev/null 2>&1 <<'EOF' || true
table inet f50pro_uplink_guard
delete table inet f50pro_uplink_guard
table inet f50pro_uplink_guard {
    chain forward {
        type filter hook forward priority -5; policy accept;
        oifname "phy0-sta0" meta l4proto tcp reject with tcp reset
        oifname "phy0-sta0" drop
        iifname "phy0-sta0" drop
    }
}
EOF
            ;;
        wifi_first_v6_standby)
            # Suppress IPv6 data egress/leak on standby cellular while keeping IPv4 metric-50 failover instant
            nft -f - >/dev/null 2>&1 <<'EOF'
table inet f50pro_uplink_guard
delete table inet f50pro_uplink_guard
table inet f50pro_uplink_guard {
    chain forward {
        type filter hook forward priority -5; policy accept;
        meta nfproto ipv6 oifname "sipa_eth*" meta l4proto tcp reject with tcp reset
        meta nfproto ipv6 oifname "sipa_eth*" reject with icmpv6 type no-route
    }
    chain output {
        type filter hook output priority -5; policy accept;
        meta nfproto ipv6 oifname "sipa_eth*" udp sport 546 udp dport 547 accept
        meta nfproto ipv6 oifname "sipa_eth*" icmpv6 type { nd-router-solicit, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } accept
        meta nfproto ipv6 oifname "sipa_eth*" meta l4proto tcp reject with tcp reset
        meta nfproto ipv6 oifname "sipa_eth*" reject with icmpv6 type no-route
    }
}
EOF
            ;;
        clear|off|dual|wifi_first|cell_first)
            nft delete table inet f50pro_uplink_guard >/dev/null 2>&1 || true
            ;;
    esac
}

# Delete only existing default routes: an empty flush still emits netlink events
# that mu300cell-v6.sh turns into netifd updates (and thus more iface hotplugs).
drop_default_route() {
    [ -n "$(ip "$1" route show default dev "$2" 2>/dev/null || true)" ] || return 0
    ip "$1" route flush default dev "$2" 2>/dev/null || true
}

# A route flush does not stop kernel RA processing: with accept_ra_defrtr=1 an
# in-flight RS reply (mu300cell.sh's disable_ipv6 1->0 cycle sends up to 3 RS,
# 4 s apart) or an unsolicited carrier RA re-installs "default via fe80::1 proto
# ra" right after the flush. wifi_only turns it off; every other mode restores 1.
set_sipa_ra_defrtr() {
    local val="${1:-1}" conf_dir="${F50PRO_SYSFS_IPV6_CONF_DIR:-/proc/sys/net/ipv6/conf}" dev p
    [ "$val" = "0" ] || val=1
    for dev in $( { ip -o link show 2>/dev/null | awk -F': ' '/sipa_eth/{print $2}' | sed 's/@.*//'
        for p in "$conf_dir"/sipa_eth*; do [ -d "$p" ] && printf '%s\n' "${p##*/}"; done; } | sort -u); do
        [ -n "$dev" ] || continue
        [ -w "$conf_dir/$dev/accept_ra_defrtr" ] || continue
        { printf '%s\n' "$val" > "$conf_dir/$dev/accept_ra_defrtr"; } 2>/dev/null || true
    done
    return 0
}

clear_sipa_default_routes() {
    local dev
    set_sipa_ra_defrtr 0
    for dev in $(ip -o link show 2>/dev/null | awk -F': ' '/sipa_eth/{print $2}' | sed 's/@.*//'); do
        [ -n "$dev" ] || continue
        drop_default_route -4 "$dev"
        drop_default_route -6 "$dev"
    done
}

clear_sta_default_routes() {
    drop_default_route -4 phy0-sta0
    drop_default_route -6 phy0-sta0
}

get_sta_primary_net() {
    local net=""
    net="$(uci -q get wireless.wwan_sta.network 2>/dev/null || true)"
    [ -n "$net" ] || net="wwan"
    printf '%s' "$net"
}

sta_has_live_default_route() {
    local ev_iface="${1:-}" ev_action="${2:-}" sta_net="" sta_dev="${F50PRO_STA_DEV:-phy0-sta0}"
    sta_net="$(get_sta_primary_net)"
    if [ "$ev_action" = "ifdown" ] && [ "$ev_iface" = "$sta_net" ]; then
        return 1
    fi
    if [ -n "$(ip -4 route show default dev "$sta_dev" 2>/dev/null || true)" ]; then
        return 0
    fi
    if [ -n "$(ip -6 route show default dev "$sta_dev" 2>/dev/null || true)" ]; then
        return 0
    fi
    return 1
}

solicit_sipa_ra() {
    local dev
    for dev in $(ip -o link show up 2>/dev/null | awk -F': ' '/sipa_eth/{print $2}' | sed 's/@.*//'); do
        [ -n "$dev" ] || continue
        [ -z "$(ip -6 route show default dev "$dev" 2>/dev/null || true)" ] || continue
        if [ -n "${F50PRO_RS_HELPER:-}" ]; then
            "$F50PRO_RS_HELPER" "$dev" >/dev/null 2>&1 || true
        elif command -v python3 >/dev/null 2>&1; then
            python3 -c '
import socket, struct, sys
idx = socket.if_nametoindex(sys.argv[1])
s = socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6)
s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_HOPS, 255)
pkt = struct.pack("!BBHI", 133, 0, 0, 0)
info = struct.pack("=16sI", b"\0" * 16, idx)
s.sendmsg([pkt], [(socket.IPPROTO_IPV6, socket.IPV6_PKTINFO, info)], 0, ("ff02::2", 0, 0, idx))
s.close()
' "$dev" >/dev/null 2>&1 || true
        fi
    done
    return 0
}

reconcile_dual_uplink_ipv6() {
    local ev_iface="${1:-}" ev_action="${2:-}" cur_mode="" dev="" nft_out="" need_rs=0
    route_lock_acquire || return 0
    cur_mode="$(get_current_data_mode)"
    case "$cur_mode" in
        wifi_only|cell_only)
            route_lock_release
            return 0
            ;;
    esac
    if [ "$cur_mode" = "wifi_first" ] && sta_has_live_default_route "$ev_iface" "$ev_action"; then
        set_sipa_ra_defrtr 0
        for dev in $(ip -o link show 2>/dev/null | awk -F': ' '/sipa_eth/{print $2}' | sed 's/@.*//'); do
            [ -n "$dev" ] || continue
            drop_default_route -6 "$dev"
        done
        if command -v nft >/dev/null 2>&1; then
            nft_out="$(nft list table inet f50pro_uplink_guard 2>/dev/null || true)"
            case "$nft_out" in
                *'icmpv6 type no-route'*|*'icmpv6 no-route'*) ;;
                *)
                    apply_uplink_guard wifi_first_v6_standby || true
                    log_msg "dual-ipv6[wifi_first]: Wi-Fi default route live; suppressed standby cellular IPv6"
                    ;;
            esac
        fi
        route_lock_release
        return 0
    fi
    if command -v nft >/dev/null 2>&1; then
        nft_out="$(nft list table inet f50pro_uplink_guard 2>/dev/null || true)"
        if [ -n "$nft_out" ]; then
            apply_uplink_guard clear || true
            log_msg "dual-ipv6[$cur_mode]: cleared standby cellular IPv6 guard (ev=${ev_iface:-none}:${ev_action:-none})"
        fi
    fi
    set_sipa_ra_defrtr 1
    for dev in $(ip -o link show up 2>/dev/null | awk -F': ' '/sipa_eth/{print $2}' | sed 's/@.*//'); do
        [ -n "$dev" ] || continue
        if [ -z "$(ip -6 route show default dev "$dev" 2>/dev/null || true)" ]; then
            need_rs=1
            break
        fi
    done
    route_lock_release
    if [ "$need_rs" = "1" ]; then
        solicit_sipa_ra
        if [ "$ev_iface" != "retry" ] && [ "${F50PRO_NO_ASYNC_RS:-0}" != "1" ]; then
            ( sleep 2; "${F50PRO_KEY_DISPATCH:-/usr/libexec/f50pro-key-dispatch.sh}" reconcile-dual-ipv6 retry rs >/dev/null 2>&1 ) </dev/null >/dev/null 2>&1 9>&- 5>&- &
        fi
    fi
    return 0
}

# Last line of defence after a switch to cell_only: the renew is asynchronous and
# an unchanged bearer sends no netifd update, so a default route lost in between
# would never come back on its own. Checked under the route lock against the
# committed mode, so it can never re-add the cellular route after a newer
# switch to wifi_only.
ensure_cell_default_route() {
    local dev="$1" have=""
    [ -n "$dev" ] || return 0
    route_lock_acquire || { log_msg "data-mode[cell_only]: route lock busy; default route check skipped"; return 0; }
    if [ "$(cat "$MODE_FILE" 2>/dev/null || true)" = "cell_only" ]; then
        have="$(ip -4 route show default dev "$dev" 2>/dev/null || true)"
        if [ -z "$have" ]; then
            if ip -4 route replace default dev "$dev" metric 10 2>/dev/null; then
                log_msg "data-mode[cell_only]: IPv4 default route via $dev was missing after renew; restored (metric 10)"
            else
                log_msg "data-mode[cell_only]: WARN IPv4 default route via $dev missing and restore failed"
            fi
        fi
    fi
    route_lock_release
}

wan_is_ready_now() {
    local st=""
    st="$(ubus -t 2 call network.interface.wan status 2>/dev/null || true)"
    [ -n "$st" ] || return 1
    ucode -e '
let st = null;
try { st = json(ARGV[0]); } catch (e) {}
if (!st || !st.up) exit(1);
let dev = st.l3_device || st.device || "";
if (!dev) exit(1);
let has_v4 = (type(st["ipv4-address"]) == "array" && length(st["ipv4-address"]) > 0 && st["ipv4-address"][0].address);
let has_v6 = (type(st["ipv6-address"]) == "array" && length(st["ipv6-address"]) > 0 && st["ipv6-address"][0].address);
if (!has_v4 && !has_v6) exit(1);
print(dev);
' "$st" 2>/dev/null
}

wwan_is_ready_now() {
    local st="" info=""
    iw dev phy0-sta0 link 2>/dev/null | grep -q 'Connected to ' || return 1
    st="$(ubus -t 2 call network.interface.wwan status 2>/dev/null || true)"
    [ -n "$st" ] || return 1
    info="$(ucode -e '
import * as fs from "fs";
let st = null;
try { st = json(ARGV[0]); } catch (e) {}
if (!st || !st.up) exit(1);
let dev = st.l3_device || st.device || "phy0-sta0";
let ip = (type(st["ipv4-address"]) == "array" && length(st["ipv4-address"]) > 0) ? (st["ipv4-address"][0].address || "") : "";
if (!ip) exit(1);
let gw = "";
function find_gw(arr) {
    if (type(arr) != "array") return "";
    for (let r in arr) {
        if (r && r.target == "0.0.0.0" && r.mask == 0 && r.nexthop && r.nexthop != "0.0.0.0") return r.nexthop;
    }
    return "";
}
gw = find_gw(st.route) || find_gw(st.inactive && st.inactive.route);
if (!gw && st.data && type(st.data.router) == "string") gw = st.data.router;
if (!gw) gw = trim(fs.readfile(ARGV[1]) || "");
if (!gw) exit(1);
fs.writefile(ARGV[1] + ".tmp", gw + "\n");
fs.rename(ARGV[1] + ".tmp", ARGV[1]);
print(dev + "|" + ip + "|" + gw);
' "$st" "$WWAN_GW_FILE" 2>/dev/null || true)"
    [ -n "$info" ] || return 1
    printf '%s' "$info"
}

sync_active_resolv() {
    local iface="$1" st=""
    st="$(ubus -t 2 call "network.interface.$iface" status 2>/dev/null || true)"
    [ -n "$st" ] || return 0
    ucode -e '
import * as fs from "fs";
let st = null;
try { st = json(ARGV[0]); } catch (e) {}
if (!st) exit(0);
let dns = [];
function collect(arr) {
    if (type(arr) != "array") return;
    for (let x in arr) {
        if (type(x) == "string" && length(x) > 0 && index(dns, x) < 0) push(dns, x);
    }
}
collect(st["dns-server"]);
if (!length(dns) && st.inactive) collect(st.inactive["dns-server"]);
if (!length(dns)) exit(0);
let out = "# Interface " + ARGV[1] + "\n";
for (let d in dns) out += "nameserver " + d + "\n";
fs.mkdir("/tmp/resolv.conf.d");
fs.writefile("/tmp/resolv.conf.d/resolv.conf.auto.tmp", out);
fs.rename("/tmp/resolv.conf.d/resolv.conf.auto.tmp", "/tmp/resolv.conf.d/resolv.conf.auto");
' "$st" "$iface" 2>/dev/null || true
    killall -HUP dnsmasq >/dev/null 2>&1 || true
}

notify_vowifi_uplink_cutover() {
    local vw_en="0" vwr_en="0" stamp
    [ "$(uci -q get f50pro_vowifi.main.enabled 2>/dev/null || echo 0)" = "1" ] && [ -S /run/f50pro-vowifi/control.sock ] && vw_en="1"
    [ -x /usr/libexec/f50pro-vowifi-route/engine.rb ] && [ "$(uci -q get f50pro_vowifi_route.main.enabled 2>/dev/null || echo 0)" = "1" ] && vwr_en="1"
    [ "$vw_en" = "1" ] || [ "$vwr_en" = "1" ] || return 0
    stamp="$(date +%s 2>/dev/null || echo 0)-$$"
    printf '%s\n' "$stamp" > /tmp/f50pro-vowifi-cutover.stamp.tmp 2>/dev/null && \
        mv -f /tmp/f50pro-vowifi-cutover.stamp.tmp /tmp/f50pro-vowifi-cutover.stamp 2>/dev/null || true
    setsid /bin/sh -c '
stamp="$1"
vw_en="$2"
vwr_en="$3"
sleep 2
cur_stamp="$(cat /tmp/f50pro-vowifi-cutover.stamp 2>/dev/null || true)"
[ -n "$cur_stamp" ] && [ "$cur_stamp" != "$stamp" ] && exit 0
if [ "$vwr_en" = "1" ]; then
    curl -fsS --max-time 3 --noproxy "*" -X DELETE "http://127.0.0.1:19090/connections" >/dev/null 2>&1 || true
fi
if [ "$vw_en" = "1" ] && [ -S /run/f50pro-vowifi/control.sock ]; then
    curl -sS --max-time 4 --unix-socket /run/f50pro-vowifi/control.sock -X POST -H "Content-Type: application/json" \
        -d "{\"all\":true,\"respect_terminal\":true}" "http://localhost/api/reconnect" >/dev/null 2>&1 || true
fi
' _ "$stamp" "$vw_en" "$vwr_en" </dev/null >/dev/null 2>&1 9>&- &
}

cmd_sleep_old_link() {
    local expected_mode="${1:-}" expected_gen="${2:-}" cur_gen="" cur_mode=""
    [ -n "$expected_mode" ] && [ -n "$expected_gen" ] || return 0
    cur_gen="$(cat "$UPLINK_GEN_FILE" 2>/dev/null || true)"
    cur_mode="$(cat "$MODE_FILE" 2>/dev/null || true)"
    [ "$cur_gen" = "$expected_gen" ] && [ "$cur_mode" = "$expected_mode" ] || return 0
    read_switch_policy
    if [ "$expected_mode" = "wifi_only" ]; then
        log_msg "uplink-sleep: grace elapsed; powering down idle cellular bearer wan (zero Wi-Fi interruption)"
        uci set network.wan.auto='0'
        uci commit network >/dev/null 2>&1 || true
        ifdown wan >/dev/null 2>&1 9>&- || true
        ifdown wan6 >/dev/null 2>&1 9>&- || true
        route_lock_acquire || true
        clear_sipa_default_routes
        apply_uplink_guard wifi_only || true
        sync_active_resolv wwan
        route_lock_release
    elif [ "$expected_mode" = "cell_only" ] && [ "$UPLINK_SWITCH_MODE" = "exclusive_5g" ]; then
        log_msg "uplink-sleep: grace elapsed in exclusive_5g; closing repeater STA and switching to dedicated 5GHz AP"
        uci set network.wwan.auto='0'
        uci set network.wwan.defaultroute='0'
        uci set network.wwan.peerdns='0'
        uci commit network >/dev/null 2>&1 || true
        ifdown wwan >/dev/null 2>&1 9>&- || true
        apply_cell_wifi_profile
        route_lock_acquire || true
        clear_sta_default_routes
        apply_uplink_guard cell_only || true
        route_lock_release
    fi
    led_notify_refresh
}

schedule_delayed_old_link_sleep() {
    local target_mode="$1" gen="$2" grace_sec="$3" sw_mode="$4"
    [ "$grace_sec" -lt 0 ] 2>/dev/null && return 0
    if [ "$target_mode" = "wifi_only" ]; then
        if [ "$grace_sec" -eq 0 ] 2>/dev/null; then
            uci set network.wan.auto='0'
            uci commit network >/dev/null 2>&1 || true
            ifdown wan >/dev/null 2>&1 9>&- || true
            ifdown wan6 >/dev/null 2>&1 9>&- || true
            clear_sipa_default_routes
            apply_uplink_guard wifi_only || true
            sync_active_resolv wwan
            log_msg "uplink-sleep: immediately closed idle cellular bearer wan (grace=0s)"
        else
            setsid /bin/sh -c 'sleep "$1"; /usr/libexec/f50pro-key-dispatch.sh sleep-old-link wifi_only "$2" >/dev/null 2>&1' _ "$grace_sec" "$gen" </dev/null >/dev/null 2>&1 9>&- &
        fi
    elif [ "$target_mode" = "cell_only" ] && [ "$sw_mode" = "exclusive_5g" ]; then
        if [ "$grace_sec" -eq 0 ] 2>/dev/null; then
            uci set network.wwan.auto='0'
            uci set network.wwan.defaultroute='0'
            uci set network.wwan.peerdns='0'
            uci commit network >/dev/null 2>&1 || true
            ifdown wwan >/dev/null 2>&1 9>&- || true
            clear_sta_default_routes
            apply_cell_wifi_profile
            apply_uplink_guard cell_only || true
        else
            setsid /bin/sh -c 'sleep "$1"; /usr/libexec/f50pro-key-dispatch.sh sleep-old-link cell_only "$2" >/dev/null 2>&1' _ "$grace_sec" "$gen" </dev/null >/dev/null 2>&1 9>&- &
        fi
    fi
}

snap_uci_val() {
    local v=""
    if v="$(uci -q get "$1" 2>/dev/null)"; then
        printf '%s' "$v"
    else
        printf '__UNSET__'
    fi
}

restore_uci_val() {
    local k="$1" v="$2"
    if [ "$v" = "__UNSET__" ]; then
        uci -q delete "$k" >/dev/null 2>&1 || true
    else
        uci set "$k=$v" >/dev/null 2>&1 || true
    fi
}

_snapshot_network_uplinks() {
    s_wan_dis="$(snap_uci_val network.wan.disabled)"
    s_wan_auto="$(snap_uci_val network.wan.auto)"
    s_wan_def="$(snap_uci_val network.wan.defaultroute)"
    s_wan_met="$(snap_uci_val network.wan.metric)"
    s_wwan_dis="$(snap_uci_val "network.${1}.disabled")"
    s_wwan_auto="$(snap_uci_val "network.${1}.auto")"
    s_wwan_def="$(snap_uci_val "network.${1}.defaultroute")"
    s_wwan_peer="$(snap_uci_val "network.${1}.peerdns")"
    s_wwan_met="$(snap_uci_val "network.${1}.metric")"
}

_restore_network_uplinks() {
    restore_uci_val network.wan.disabled "$s_wan_dis"
    restore_uci_val network.wan.auto "$s_wan_auto"
    restore_uci_val network.wan.defaultroute "$s_wan_def"
    restore_uci_val network.wan.metric "$s_wan_met"
    restore_uci_val "network.${1}.disabled" "$s_wwan_dis"
    restore_uci_val "network.${1}.auto" "$s_wwan_auto"
    restore_uci_val "network.${1}.defaultroute" "$s_wwan_def"
    restore_uci_val "network.${1}.peerdns" "$s_wwan_peer"
    restore_uci_val "network.${1}.metric" "$s_wwan_met"
}

_restore_uplink_snapshot() {
    restore_uci_val network.@globals[0].packet_steering "$s_glob_ps"
    restore_uci_val network.@globals[0].packet_steering_flows "$s_glob_psf"
    restore_uci_val network.@globals[0].steering_flows "$s_glob_sf"
    _restore_network_uplinks wwan
    uci commit network >/dev/null 2>&1 || true
    ubus call network reload >/dev/null 2>&1 9>&- || true
    if [ "$wireless_mutated" = "1" ]; then
        restore_uci_val wireless.radio0.disabled "$s_rad_dis"
        restore_uci_val wireless.radio0.band "$s_rad_band"
        restore_uci_val wireless.radio0.channel "$s_rad_ch"
        restore_uci_val wireless.radio0.htmode "$s_rad_ht"
        restore_uci_val wireless.radio0.channels "$s_rad_chs"
        restore_uci_val wireless.radio0.acs_exclude_dfs "$s_rad_dfs"
        if uci -q get wireless.wwan_sta >/dev/null 2>&1; then
            restore_uci_val wireless.wwan_sta.disabled "$s_sta_dis"
        fi
        if uci -q get wireless.default_radio0 >/dev/null 2>&1; then
            restore_uci_val wireless.default_radio0.disabled "$s_ap_dis"
        fi
        uci commit wireless >/dev/null 2>&1 || true
        /usr/libexec/f50pro-wifi-repeater.sh trigger_reload >/dev/null 2>&1 9>&- || wifi reload >/dev/null 2>&1 9>&- || true
    fi
    if [ "$s_uplink_gen" = "__ABSENT__" ]; then
        rm -f "$UPLINK_GEN_FILE" 2>/dev/null || true
    else
        printf '%s\n' "$s_uplink_gen" > "${UPLINK_GEN_FILE}.tmp.$$" 2>/dev/null && mv -f "${UPLINK_GEN_FILE}.tmp.$$" "$UPLINK_GEN_FILE" 2>/dev/null || rm -f "${UPLINK_GEN_FILE}.tmp.$$" 2>/dev/null || true
    fi
}

_rollback_failed_cutover() {
    local target_mode="$1"
    # The snapshot restore reloads network/wireless; never do that holding the route lock.
    route_lock_release
    _restore_uplink_snapshot
    if [ "$target_mode" = "wifi_only" ] && [ "$prev_mode" = "cell_only" ]; then
        clear_sta_default_routes
    elif [ "$target_mode" = "cell_only" ] && { [ "$did_pre_wan_up" = "1" ] || [ "$prev_mode" = "wifi_only" ]; }; then
        ifdown wan >/dev/null 2>&1 9>&- || true
        ifdown wan6 >/dev/null 2>&1 9>&- || true
        clear_sipa_default_routes
    fi
    # Any restored mode other than wifi_only must accept the carrier's RA default again.
    [ "$prev_mode" = "wifi_only" ] || set_sipa_ra_defrtr 1
    if [ -n "$s_def_v4" ]; then
        local rline=""
        printf '%s\n' "$s_def_v4" | while IFS= read -r rline; do
            [ -n "$rline" ] || continue
            # shellcheck disable=SC2086
            ip -4 route replace $rline 2>/dev/null || true
        done
    else
        ip -4 route flush default 2>/dev/null || true
    fi
    if [ -n "$s_def_v6" ]; then
        local rline6=""
        printf '%s\n' "$s_def_v6" | while IFS= read -r rline6; do
            [ -n "$rline6" ] || continue
            # shellcheck disable=SC2086
            ip -6 route replace $rline6 2>/dev/null || true
        done
    elif [ -n "${wan_dev:-}" ] && [ "$target_mode" = "cell_only" ]; then
        ip -6 route flush default dev "$wan_dev" 2>/dev/null || true
    fi
    apply_uplink_guard "$prev_mode" || true
    if [ "$prev_mode" = "wifi_only" ]; then
        sync_active_resolv wwan
    elif [ "$prev_mode" = "cell_only" ]; then
        sync_active_resolv wan
    fi
}

# Keep the committed routing policy intact while waiting for the new uplink.
# OpenWrt ifup reloads netifd and explicitly starts an interface even with
# auto=0. A disabled interface first needs to exist in netifd, so enable it
# with autostart off. A cold boot here still honours the previous policy.
prepare_uplink_interface() {
    local iface="$1" disabled="$2"
    if [ "$disabled" = "1" ]; then
        uci set "network.$iface.auto=0" &&
            uci set "network.$iface.disabled=0" &&
            uci commit network || return 1
    fi
    ubus call network reload >/dev/null 2>&1 9>&-
}

apply_data_mode_internal() {
    local mode="$1" cur_ps gen="" wan_dev="" wwan_info="" wwan_dev="" wwan_ip="" wwan_gw="" i=0 prev_mode=""
    local s_wan_dis s_wan_auto s_wan_def s_wan_met
    local s_wwan_dis s_wwan_auto s_wwan_def s_wwan_peer s_wwan_met
    local s_rad_dis s_rad_band s_rad_ch s_rad_ht s_rad_chs s_rad_dfs s_sta_dis s_ap_dis
    local s_glob_ps s_glob_psf s_glob_sf s_def_v4 s_def_v6 s_uplink_gen mode_dir mode_tmp
    local wireless_mutated=0 did_pre_wan_up=0
    WIFI_RELOAD_PENDING=0
    s_glob_ps="$(snap_uci_val network.@globals[0].packet_steering)"
    s_glob_psf="$(snap_uci_val network.@globals[0].packet_steering_flows)"
    s_glob_sf="$(snap_uci_val network.@globals[0].steering_flows)"
    _snapshot_network_uplinks wwan
    s_rad_dis="$(snap_uci_val wireless.radio0.disabled)"
    s_rad_band="$(snap_uci_val wireless.radio0.band)"
    s_rad_ch="$(snap_uci_val wireless.radio0.channel)"
    s_rad_ht="$(snap_uci_val wireless.radio0.htmode)"
    s_rad_chs="$(snap_uci_val wireless.radio0.channels)"
    s_rad_dfs="$(snap_uci_val wireless.radio0.acs_exclude_dfs)"
    s_sta_dis="$(snap_uci_val wireless.wwan_sta.disabled)"
    s_ap_dis="$(snap_uci_val wireless.default_radio0.disabled)"
    s_def_v4="$(ip -4 route show default 2>/dev/null || true)"
    s_def_v6="$(ip -6 route show default 2>/dev/null || true)"
    if [ -e "$UPLINK_GEN_FILE" ]; then
        s_uplink_gen="$(cat "$UPLINK_GEN_FILE" 2>/dev/null || true)"
    else
        s_uplink_gen="__ABSENT__"
    fi

    read_switch_policy
    prev_mode="$(get_current_data_mode)"
    # Enable multi-core packet steering (using OpenWrt's actual steering_flows key) without downgrading mode 2
    cur_ps="$(uci -q get network.@globals[0].packet_steering || echo 0)"
    if [ "$cur_ps" != "1" ] && [ "$cur_ps" != "2" ]; then
        uci set network.@globals[0].packet_steering='1'
    fi
    uci -q delete network.@globals[0].packet_steering_flows || true
    uci set network.@globals[0].steering_flows='128'

    if [ "$mode" = "wifi_only" ]; then
        # Phase 1 (Make-Before-Break): Ensure Wi-Fi repeater STA + IP/GW is UP BEFORE cutting over!
        wwan_info="$(wwan_is_ready_now || true)"
        if [ -z "$wwan_info" ]; then
            log_msg "data-mode[wifi_only]: Make-Before-Break pre-bringing up Wi-Fi repeater wwan (cellular stays active)"
            if [ "$prev_mode" = "cell_only" ]; then
                apply_uplink_guard cell_pre_wifi || true
            fi
            if ! prepare_uplink_interface wwan "$s_wwan_dis"; then
                _rollback_failed_cutover wifi_only
                return 1
            fi
            wireless_mutated=1
            if ! F50PRO_ASYNC_WIFI_RELOAD=0 apply_repeater_wifi_profile; then
                _rollback_failed_cutover wifi_only
                return 1
            fi
            ifup wwan >/dev/null 2>&1 9>&- || true
            i=0
            while [ "$i" -lt 18 ]; do
                wwan_info="$(wwan_is_ready_now || true)"
                [ -n "$wwan_info" ] && break
                i=$((i + 1))
                sleep 1
            done
            if [ -z "$wwan_info" ]; then
                log_msg "data-mode[wifi_only]: Make-Before-Break aborted (upstream Wi-Fi unreachable); keeping previous mode=$prev_mode"
                _rollback_failed_cutover wifi_only
                LAST_MODE_ERR_CODE="wwan_bringup_failed"
                LAST_MODE_ERR_MSG="上级 Wi-Fi 当前不可达或获取 IP 超时，已保持当前蜂窝数据在线不断网"
                return 1
            fi
        fi

        wwan_dev="${wwan_info%%|*}"
        wwan_ip="${wwan_info#*|}"
        wwan_gw="${wwan_ip#*|}"
        wwan_ip="${wwan_ip%%|*}"

        # Phase 2: Atomic route cutover + kernel software block on cellular (zero Wi-Fi AP drop!)
        if ! gen="$(bump_uplink_gen)"; then
            _rollback_failed_cutover wifi_only
            LAST_MODE_ERR_CODE="uplink_gen_failed"
            LAST_MODE_ERR_MSG="更新切换代数标识失败，已回滚到原网络配置"
            return 1
        fi
        iw dev "$wwan_dev" set power_save off >/dev/null 2>&1 || true
        if ! {
            uci set network.wan.disabled='0' &&
            uci set network.wan.auto='0' &&
            uci set network.wwan.disabled='0' &&
            uci set network.wwan.auto='1' &&
            uci set network.wwan.defaultroute='1' &&
            uci set network.wwan.peerdns='1' &&
            uci set network.wwan.metric='10' &&
            uci commit network
        }; then
            _rollback_failed_cutover wifi_only
            return 1
        fi

        # Critical section shared with 97-f50pro-data-mode: routes + mode file + old-link strip + resolv.
        if ! route_lock_acquire; then
            _rollback_failed_cutover wifi_only
            LAST_MODE_ERR_CODE="route_lock_busy"
            LAST_MODE_ERR_MSG="出口路由正被其它网络事件更新，已回滚到原网络配置，请稍后重试"
            return 1
        fi
        if ! managed_primary_metric || {
            ! ip -4 route replace default via "$wwan_gw" dev "$wwan_dev" src "$wwan_ip" metric 10 2>/dev/null &&
            ! ip -4 route replace default via "$wwan_gw" dev "$wwan_dev" metric 10 2>/dev/null
        }; then
            _rollback_failed_cutover wifi_only
            LAST_MODE_ERR_CODE="wwan_route_failed"
            LAST_MODE_ERR_MSG="Wi-Fi 默认路由设置失败，未执行旧链路清理"
            return 1
        fi
        if ! prune_uplink_v4 "$wwan_dev" 10 40 || ! apply_uplink_guard wifi_only; then
            _rollback_failed_cutover wifi_only
            LAST_MODE_ERR_CODE="uplink_guard_failed"
            LAST_MODE_ERR_MSG="切换规则加载失败，已回滚到原网络配置"
            return 1
        fi
        mode_dir="$(dirname "$MODE_FILE")"
        mode_tmp="${MODE_FILE}.tmp.$$"
        if ! mkdir -p "$mode_dir" 2>/dev/null || ! printf 'wifi_only\n' > "$mode_tmp" 2>/dev/null || ! mv -f "$mode_tmp" "$MODE_FILE" 2>/dev/null; then
            rm -f "$mode_tmp" 2>/dev/null || true
            _rollback_failed_cutover wifi_only
            LAST_MODE_ERR_CODE="mode_file_write_failed"
            LAST_MODE_ERR_MSG="写入出口模式文件失败，已回滚到原网络配置"
            return 1
        fi
        clear_sipa_default_routes
        sync_active_resolv wwan
        route_lock_release
        /etc/init.d/packet_steering reload >/dev/null 2>&1 9>&- || true
        notify_vowifi_uplink_cutover

        # Phase 3: Delayed low-power teardown of idle cellular bearer (zero impact if switched back early!)
        schedule_delayed_old_link_sleep wifi_only "$gen" "$OLD_LINK_SLEEP_SEC" "$UPLINK_SWITCH_MODE"
        log_msg "data-mode: seamless cutover -> wifi_only (via $wwan_gw/$wwan_dev; cellular nft-blocked, sleep=${OLD_LINK_SLEEP_SEC}s)"
    elif [ "$mode" = "cell_only" ]; then
        # Phase 1 (Make-Before-Break): Bring up cellular wan BEFORE touching Wi-Fi route!
        wan_dev="$(wan_is_ready_now || true)"
        if [ -z "$wan_dev" ]; then
            did_pre_wan_up=1
            log_msg "data-mode[cell_only]: Make-Before-Break pre-bringing up cellular wan while Wi-Fi stays active"
            apply_uplink_guard wifi_pre_cell || true
            if ! prepare_uplink_interface wan "$s_wan_dis"; then
                _rollback_failed_cutover cell_only
                return 1
            fi
            ifup wan >/dev/null 2>&1 9>&- || true
            i=0
            while [ "$i" -lt 16 ]; do
                wan_dev="$(wan_is_ready_now || true)"
                [ -n "$wan_dev" ] && break
                i=$((i + 1))
                sleep 1
            done
            if [ -z "$wan_dev" ]; then
                log_msg "data-mode[cell_only]: Make-Before-Break aborted (cellular wan failed to come up); rolling back to $prev_mode"
                _rollback_failed_cutover cell_only
                LAST_MODE_ERR_CODE="wan_bringup_failed"
                LAST_MODE_ERR_MSG="蜂窝链路建立超时或拨号失败，已保持当前 Wi-Fi 中继在线不断网"
                return 1
            fi
        fi

        # Phase 2: Atomic route cutover + kernel software block on Wi-Fi STA (zero hotspot drop!)
        if ! gen="$(bump_uplink_gen)"; then
            _rollback_failed_cutover cell_only
            LAST_MODE_ERR_CODE="uplink_gen_failed"
            LAST_MODE_ERR_MSG="更新切换代数标识失败，已回滚到原网络配置"
            return 1
        fi
        # Cache current Wi-Fi gateway before setting defaultroute=0 so switching back to Wi-Fi is instant!
        wwan_is_ready_now >/dev/null 2>&1 || true
        local wwan_auto=0
        if [ "$UPLINK_SWITCH_MODE" = "seamless" ]; then
            wwan_auto=1
        fi
        if ! {
            uci set network.wan.disabled='0' &&
            uci set network.wan.auto='1' &&
            uci set network.wan.defaultroute='1' &&
            uci set network.wan.metric='10' &&
            uci set network.wwan.disabled='0' &&
            uci set network.wwan.auto="$wwan_auto" &&
            uci set network.wwan.defaultroute='0' &&
            uci set network.wwan.peerdns='0' &&
            uci set network.wwan.metric='50' &&
            uci commit network
        }; then
            _rollback_failed_cutover cell_only
            return 1
        fi

        # Critical section shared with 97-f50pro-data-mode: a wan hotplug that read the old
        # wifi_only value can no longer strip this route after it is installed.
        if ! route_lock_acquire; then
            _rollback_failed_cutover cell_only
            LAST_MODE_ERR_CODE="route_lock_busy"
            LAST_MODE_ERR_MSG="出口路由正被其它网络事件更新，已回滚到原网络配置，请稍后重试"
            return 1
        fi
        set_sipa_ra_defrtr 1
        if ! managed_primary_metric || ! ip -4 route replace default dev "$wan_dev" metric 10 2>/dev/null; then
            _rollback_failed_cutover cell_only
            LAST_MODE_ERR_CODE="wan_route_failed"
            LAST_MODE_ERR_MSG="蜂窝默认路由设置失败，未执行旧链路清理"
            return 1
        fi
        if ip -6 -o addr show dev "$wan_dev" scope global 2>/dev/null | grep -q 'inet6 '; then
            ip -6 route replace default dev "$wan_dev" metric 100 2>/dev/null || true
        fi
        if ! prune_uplink_v4 "$wan_dev" 10 50 || ! apply_uplink_guard cell_only; then
            _rollback_failed_cutover cell_only
            LAST_MODE_ERR_CODE="uplink_guard_failed"
            LAST_MODE_ERR_MSG="切换规则加载失败，已回滚到原网络配置"
            return 1
        fi
        mode_dir="$(dirname "$MODE_FILE")"
        mode_tmp="${MODE_FILE}.tmp.$$"
        if ! mkdir -p "$mode_dir" 2>/dev/null || ! printf 'cell_only\n' > "$mode_tmp" 2>/dev/null || ! mv -f "$mode_tmp" "$MODE_FILE" 2>/dev/null; then
            rm -f "$mode_tmp" 2>/dev/null || true
            _rollback_failed_cutover cell_only
            LAST_MODE_ERR_CODE="mode_file_write_failed"
            LAST_MODE_ERR_MSG="写入出口模式文件失败，已回滚到原网络配置"
            return 1
        fi
        if ip -4 route show default dev "$wan_dev" 2>/dev/null | grep -qEv ' metric [0-9]+'; then
            ip -4 route del default dev "$wan_dev" metric 0 2>/dev/null || true
            ip -4 route replace default dev "$wan_dev" metric 10 2>/dev/null || true
        fi
        clear_sta_default_routes
        sync_active_resolv wan
        route_lock_release
        ubus call network.interface.wan renew >/dev/null 2>&1 9>&- || true
        ensure_cell_default_route "$wan_dev"
        /etc/init.d/packet_steering reload >/dev/null 2>&1 9>&- || true
        iw dev phy0-sta0 set power_save on >/dev/null 2>&1 || true
        notify_vowifi_uplink_cutover

        # Phase 3: Seamless keeps phy0-sta0 power-save standby (zero AP drop); exclusive_5g sleeps old Wi-Fi after grace
        schedule_delayed_old_link_sleep cell_only "$gen" "$OLD_LINK_SLEEP_SEC" "$UPLINK_SWITCH_MODE"
        # Async post-dial QoS refresh once carrier AMBR settles (~8s); close FD 9 so child never holds flock!
        setsid /bin/sh -c 'sleep 8; /usr/libexec/f50pro-key-dispatch.sh refresh-qos' </dev/null >/dev/null 2>&1 9>&- &
        log_msg "data-mode: seamless cutover -> cell_only (dev=$wan_dev; Wi-Fi STA nft-blocked + power_save on, mode=$UPLINK_SWITCH_MODE)"
    else
        return 1
    fi
    led_notify_refresh
}

# ==================== ATOMIC ACTIONS ====================

ensure_cellular_wan_up() {
    local caller="${1:-self}" allow_autostart_true="${2:-0}" cur_mode=""
    cur_mode="$(get_current_data_mode)"
    case "$cur_mode" in
        cell_only|cell_first|wifi_first) ;;
        *) return 0 ;;
    esac
    [ ! -d "$RUN/unisoc-data-sim-switch" ] && [ ! -d "$RUN/unisoc-modem-lock-apply" ] && \
        [ ! -e "$RUN/mu300/f50pro-switch-incomplete" ] && \
        [ ! -e "$RUN/mu300-mobile-data-manual-down" ] && [ ! -e /run/mu300-mobile-data-manual-down ] || return 0
    [ "$(uci -q get network.wan.disabled || echo 0)" != "1" ] || return 0
    [ "$(uci -q get network.wan.auto || echo 1)" = "1" ] || return 0
    local wan_st wan_up wan_pending wan_auto
    wan_st="$(ubus -t 3 call network.interface.wan status 2>/dev/null || true)"
    [ -n "$wan_st" ] || return 0
    wan_up="$(printf '%s' "$wan_st" | jsonfilter -e '@.up' 2>/dev/null || echo unknown)"
    wan_pending="$(printf '%s' "$wan_st" | jsonfilter -e '@.pending' 2>/dev/null || echo unknown)"
    wan_auto="$(printf '%s' "$wan_st" | jsonfilter -e '@.autostart' 2>/dev/null || echo unknown)"
    if [ "$allow_autostart_true" = "1" ]; then
        [ "$wan_up" = "false" ] && [ "$wan_pending" = "false" ] || return 0
    else
        [ "$wan_up" = "false" ] && [ "$wan_pending" = "false" ] && [ "$wan_auto" = "false" ] || return 0
    fi
    local st board active_card stack active_res
    st="$(get_phys_status)"
    board="$(printf '%s' "$st" | jsonfilter -e '@.board_id' 2>/dev/null || true)"
    active_card="$(get_live_active_card)"
    [ -n "$board" ] && [ -n "$active_card" ] || return 0
    is_card_vowifi_protected "$board" "$active_card" && return 0
    stack="$(card_stack "$board" "$active_card")"
    [ -n "$stack" ] || return 0
    is_slot_roaming_blocked "$stack" && return 0
    # An over-quota card stays off by design; never let the watchdog redial it.
    is_slot_quota_blocked "$stack" && return 0
    active_res="$(check_active_data_card_status 3 || true)"
    case "$active_res" in
        VALID:*) ;;
        *) return 0 ;;
    esac
    log_msg "$caller: detected stranded down wan in $cur_mode (up=false, pending=false, autostart=$wan_auto) with valid card $active_card; bringing up wan"
    ifup wan >/dev/null 2>&1 9>&- || log_msg "$caller: WARN ifup wan failed during recovery"
}

ensure_cell_only_wan_up() {
    [ "$(get_current_data_mode)" = "cell_only" ] || return 0
    ensure_cellular_wan_up "${1:-self}"
}

mounted_ready_cards() {
    local mboard="$1" mr0="$2" mr1="$3" mout="" mc ms mpin
    for mc in "$mr0" "$mr1"; do
        case "$mc" in [0-9]|[0-9][0-9]) ;; *) continue ;; esac
        case " $mout " in *" $mc "*) continue ;; esac
        is_card_vowifi_protected "$mboard" "$mc" && continue
        ms="$(card_stack "$mboard" "$mc")"
        [ -n "$ms" ] || continue
        mpin="$(at_query_slot "$ms" 'AT+CPIN?' 3 2>/dev/null || true)"
        case "$mpin" in
            *'+CPIN: READY'*|*'+CPIN:READY'*|*'+CME ERROR: 14'*)
                mout="$mout $mc"
                ;;
        esac
    done
    printf '%s' "${mout# }"
}

has_switchable_target() {
    local _vlist="$1" _cur="$2" _brd="$3" _cnt _inel=0
    _cnt="$(count_words "$_vlist")"
    if [ -z "$_cur" ] || is_card_vowifi_protected "$_brd" "$_cur"; then
        _inel=1
    else
        case " $_vlist " in
            *" $_cur "*) _inel=0 ;;
            *) _inel=1 ;;
        esac
    fi
    [ "$_cnt" -ge 2 ] || { [ "$_cnt" -eq 1 ] && [ "$_inel" = "1" ]; }
}

act_sim_switch_valid() {
    local quiet_led="${1:-0}"
    log_msg "action[sim_switch_valid]: cycle valid SIM requested"
    ensure_modem_radio_ready || true
    if [ -e "$RUN/mu300/f50pro-switch-incomplete" ] && [ ! -d "$RUN/unisoc-data-sim-switch" ]; then
        log_msg "action[sim_switch_valid]: detected stale f50pro-switch-incomplete without active switch; running radio-on reconciliation"
        "$BIN/mobile-data" radio-on >/dev/null 2>&1 9>&- || true
    fi

    local st board cur_card r0 r1 raw_valid_list="" valid_list="" mounted_ready="" excluded_cards count vw_slots
    st="$(get_phys_status)"
    board="$(printf '%s' "$st" | jsonfilter -e '@.board_id' 2>/dev/null || true)"
    cur_card="$(get_active_card)"
    r0="$(printf '%s' "$st" | jsonfilter -e '@.logical_cards[0]' 2>/dev/null || true)"
    r1="$(printf '%s' "$st" | jsonfilter -e '@.logical_cards[1]' 2>/dev/null || true)"
    vw_slots="$(get_vowifi_protected_slots)"
    if [ -z "$board" ]; then
        log_msg "action[sim_switch_valid]: board_id unavailable; refusing switch (fail-closed)"
        [ "$quiet_led" = "1" ] || led_flash "net_red" 1 450 100
        return 0
    fi

    raw_valid_list="$(read_cached_valid_cards 2>/dev/null || true)"
    valid_list="$(filter_non_vowifi_cards "$board" "$raw_valid_list")"
    if ! has_switchable_target "$valid_list" "$cur_card" "$board"; then
        mounted_ready="$(mounted_ready_cards "$board" "$r0" "$r1")"
        mounted_ready="$(filter_non_vowifi_cards "$board" "$mounted_ready")"
        if has_switchable_target "$mounted_ready" "$cur_card" "$board"; then
            valid_list="$mounted_ready"
            log_msg "action[sim_switch_valid]: fast mounted-slot switch without full scan [cards=$valid_list, cur=${cur_card:-none}]"
        else
            log_msg "action[sim_switch_valid]: valid-SIM cache absent/stale and no switchable mounted peer; running bearer-safe probe"
            [ "$quiet_led" = "1" ] || led_flash "net_blue" 1 180 120
            cmd_probe_sims --safe >/dev/null || true
            st="$(get_phys_status)"
            cur_card="$(get_active_card)"
            raw_valid_list="$(read_cached_valid_cards 2>/dev/null || read_cached_valid_cards 1 2>/dev/null || true)"
            valid_list="$(filter_non_vowifi_cards "$board" "$raw_valid_list")"
        fi
    fi

    excluded_cards="$(get_vowifi_protected_cards "$board")"
    count="$(count_words "$valid_list")"

    local cur_ineligible=0
    if [ -z "$cur_card" ] || is_card_vowifi_protected "$board" "$cur_card"; then
        cur_ineligible=1
    else
        case " $valid_list " in
            *" $cur_card "*) cur_ineligible=0 ;;
            *) cur_ineligible=1 ;;
        esac
    fi

    if [ "$count" -eq 0 ] || { [ "$count" -eq 1 ] && [ "$cur_ineligible" = "0" ]; }; then
        log_msg "action[sim_switch_valid]: switchable non-VoWiFi valid SIM count=$count (cur_card=$cur_card, ineligible=$cur_ineligible), refusing switch [cards=$valid_list, vowifi_excluded=$excluded_cards]"
        [ "$quiet_led" = "1" ] || led_flash "net_red" 1 450 100
        return 0
    fi
    if [ "$count" -eq 1 ] && [ "$cur_ineligible" = "1" ]; then
        log_msg "action[sim_switch_valid]: recovering off ineligible active card $cur_card -> sole eligible non-VoWiFi card [$valid_list]"
    fi

    local after="" before="" seen=0 c
    for c in $valid_list; do
        if [ "$c" = "$cur_card" ]; then
            seen=1
        elif [ "$seen" = 1 ]; then
            after="$after $c"
        else
            before="$before $c"
        fi
    done
    local candidates="$after $before"

    [ "$quiet_led" = "1" ] || led_anim_start net alt_green_blue 35

    local switched=0 stack res target
    for target in $candidates; do
        [ "$target" = "$cur_card" ] && continue
        if is_card_vowifi_protected "$board" "$target"; then
            log_msg "action[sim_switch_valid]: skipping VoWiFi-protected card $target"
            continue
        fi
        stack="$(card_stack "$board" "$target")"
        [ -n "$stack" ] || continue
        log_msg "action[sim_switch_valid]: switching SIM $cur_card -> $target ($(card_label "$target"))"
        if safe_apply_data_card "$board" "$target"; then
            res="$(check_slot_valid "$stack" 12 6 || true)"
            case "$res" in
                VALID:*)
                    log_msg "action[sim_switch_valid]: switched to card $target (${res#VALID:})"
                    switched=1
                    break
                    ;;
                *)
                    log_msg "action[sim_switch_valid]: card $target invalid ($res), trying next"
                    ;;
            esac
        else
            log_msg "action[sim_switch_valid]: safe_apply_data_card $target failed"
        fi
    done

    if [ "$switched" = 1 ] && [ -n "$stack" ] && is_slot_quota_blocked "$stack"; then
        # The user explicitly picked this card: keep it selected (no automatic switch
        # elsewhere), but never force its bearer up while it is over quota.
        log_msg "action[sim_switch_valid]: card $target (slot $stack) is over its billing-cycle quota (auto cutoff); not bringing wan up"
        suspend_wan_for_quota "action[sim_switch_valid]" "$stack"
        [ "$quiet_led" = "1" ] || { led_anim_stop; led_bank_flash net red 1 450 100; }
    elif [ "$switched" = 1 ]; then
        if [ "$(get_current_data_mode)" = "cell_only" ]; then
            local sw_wan_st="" sw_wan_up="false" sw_wan_pending="false" sw_wan_auto="" sw_wan_dev="" sw_want_dev=""
            sw_wan_st="$(ubus -t 3 call network.interface.wan status 2>/dev/null || true)"
            if [ -z "$sw_wan_st" ]; then
                # Unknown is not "down": a blind ifup would restart a wan the switch helper
                # just started. netifd/standby-guard recover a really stranded one.
                log_msg "action[sim_switch_valid]: wan status unavailable after switch; not forcing ifup"
            else
                sw_wan_up="$(printf '%s' "$sw_wan_st" | jsonfilter -e '@.up' 2>/dev/null || echo false)"
                sw_wan_pending="$(printf '%s' "$sw_wan_st" | jsonfilter -e '@.pending' 2>/dev/null || echo false)"
                sw_wan_auto="$(printf '%s' "$sw_wan_st" | jsonfilter -e '@.autostart' 2>/dev/null || true)"
                sw_wan_dev="$(printf '%s' "$sw_wan_st" | jsonfilter -e '@.l3_device' 2>/dev/null || true)"
                if [ -r "$BIN/mu300-sim-env" ]; then
                    sw_want_dev="$( ( . "$BIN/mu300-sim-env" && mu300_sim_env "$stack" >/dev/null 2>&1 && printf '%s' "${MU300_SIM_DEVICE:-}" ) || true )"
                fi
                if [ "$sw_wan_up" = "true" ] && [ -n "$sw_want_dev" ] && [ -n "$sw_wan_dev" ] && [ "$sw_wan_dev" != "$sw_want_dev" ]; then
                    log_msg "action[sim_switch_valid]: wan still bound to stale device $sw_wan_dev (want $sw_want_dev); rebinding wan"
                    ifup wan >/dev/null 2>&1 9>&- || true
                elif [ "$sw_wan_up" != "true" ] && [ "$sw_wan_pending" != "true" ]; then
                    # mu300-physical-sim/mu300-data-sim keep an explicit ifdown off after the
                    # selection (they ifup only when autostart was set); honour the same intent.
                    if [ -e /run/mu300-mobile-data-manual-down ] || \
                       [ "$(uci -q get network.wan.disabled || echo 0)" = "1" ] || \
                       [ "$(uci -q get network.wan.auto || echo 1)" != "1" ]; then
                        log_msg "action[sim_switch_valid]: wan intentionally down (manual-down/disabled/auto=0); not forcing ifup"
                    elif [ "$sw_wan_auto" = "false" ]; then
                        ensure_cell_only_wan_up "sim_switch_valid"
                    else
                        ifup wan >/dev/null 2>&1 9>&- || true
                    fi
                fi
            fi
            setsid /bin/sh -c 'sleep 8; /usr/libexec/f50pro-key-dispatch.sh refresh-qos' </dev/null >/dev/null 2>&1 9>&- &
        fi
        [ "$quiet_led" = "1" ] || led_anim_stop
    else
        [ "$quiet_led" = "1" ] || led_anim_stop
        log_msg "action[sim_switch_valid]: no other valid SIM reachable; attempting safe rollback"
        if [ -n "$cur_card" ] && ! is_card_vowifi_protected "$board" "$cur_card"; then
            safe_apply_data_card "$board" "$cur_card" || true
        else
            log_msg "action[sim_switch_valid]: skipping rollback to VoWiFi-protected/empty card '$cur_card'"
        fi
        local cur_st="" wan_st="" wan_up="false" wan_pending="false"
        cur_st="$(check_active_data_card_status 4 || true)"
        case "$cur_st" in
            VALID:*|INVALID:searching|INVALID:transport_err|INVALID:sim_busy|INVALID:at_err|INVALID:unknown_map|INVALID:switch_incomplete)
                ensure_cell_only_wan_up "sim_switch_rollback"
                ;;
            *)
                wan_st="$(ubus -t 3 call network.interface.wan status 2>/dev/null || true)"
                wan_up="$(printf '%s' "$wan_st" | jsonfilter -e '@.up' 2>/dev/null || echo false)"
                wan_pending="$(printf '%s' "$wan_st" | jsonfilter -e '@.pending' 2>/dev/null || echo false)"
                if is_wwan_routable_now && [ "$wan_up" != "true" ] && [ "$wan_pending" != "true" ]; then
                    log_msg "action[sim_switch_valid]: 0 valid non-VoWiFi SIMs registered live ($cur_st) and repeater routable; enforcing wifi_only"
                    apply_data_mode_internal "wifi_only" || true
                else
                    log_msg "action[sim_switch_valid]: 0 valid non-VoWiFi SIMs registered live ($cur_st); keeping current mode to avoid stranding"
                fi
                ;;
        esac
        [ "$quiet_led" = "1" ] || led_bank_flash net red 2 200 150
    fi
}

act_openclash_set() {
    local want="$1" quiet_led="${2:-0}" _i
    if [ "$want" = "off" ]; then
        log_msg "action[openclash_off]: stopping OpenClash"
        [ "$quiet_led" = "1" ] || led_anim_start wifi pulse_purple 15
        uci set openclash.config.enable='0'
        uci commit openclash
        /etc/init.d/openclash stop >/dev/null 2>&1 9>&- || true
        [ "$quiet_led" = "1" ] || { led_anim_wait_min_sec 2; led_anim_stop; }
    else
        log_msg "action[openclash_on]: starting OpenClash"
        [ "$quiet_led" = "1" ] || led_anim_start wifi pulse_purple 20
        uci set openclash.config.enable='1'
        uci commit openclash
        /etc/init.d/openclash start >/dev/null 2>&1 9>&- || true
        for _i in 1 2 3 4 5 6 7 8; do
            if pidof clash_meta >/dev/null 2>&1 && netstat -lnt 2>/dev/null | grep -q ':7893 '; then
                break
            fi
            sleep 1
        done
        [ "$quiet_led" = "1" ] || { led_anim_wait_min_sec 2; led_anim_stop; }
    fi
    led_notify_refresh
}

act_openclash_toggle() {
    local quiet_led="${1:-0}" enabled running
    enabled="$(uci -q get openclash.config.enable || echo 0)"
    running="$(ps w | grep '/etc/openclash/clash' | grep -v grep | wc -l)"
    if [ "$enabled" = "1" ] || [ "$running" -gt 0 ]; then
        act_openclash_set off "$quiet_led"
    else
        act_openclash_set on "$quiet_led"
    fi
}

mode_refuse() {
    local code="$1" msg="$2" quiet_led="${3:-0}" led_seq="${4:-wifi_red net_red}"
    LAST_MODE_ERR_CODE="$code"
    LAST_MODE_ERR_MSG="$msg"
    [ "$quiet_led" = "1" ] || led_flash "$led_seq" 3 160 120
    if [ "${F50PRO_STRICT_MODE_RC:-0}" = "1" ]; then
        return 1
    fi
    return 0
}

describe_cell_refuse_reason() {
    local active_res="$1" cur_act="$2" lbl=""
    [ -n "$cur_act" ] && lbl="$(card_label "$cur_act")"
    case "$active_res" in
        INVALID:vowifi_protected)
            printf '当前默认上网卡%s正被原生 VoWiFi 占用，请先关闭 VoWiFi 或切换默认上网卡' "${lbl:+（$lbl）}" ;;
        INVALID:radio_disabled)
            printf '当前默认上网卡%s射频已关闭，请先开启该卡射频后再切换蜂窝数据' "${lbl:+（$lbl）}" ;;
        INVALID:no_sim)
            printf '当前默认上网卡槽未检测到有效 SIM 卡，无法切换蜂窝数据' ;;
        INVALID:sim_locked)
            printf '当前默认上网卡%s已锁定（PIN/PUK），请先解锁' "${lbl:+（$lbl）}" ;;
        INVALID:searching)
            printf '蜂窝网络正在搜网注册中，请稍候再试' ;;
        INVALID:unregistered)
            printf '当前默认上网卡%s尚未注册蜂窝网络，无法切换蜂窝数据' "${lbl:+（$lbl）}" ;;
        INVALID:switch_incomplete)
            printf '上次切卡事务残留未完成标记，正在恢复或请稍后再试' ;;
        INVALID:transport_err|INVALID:sim_busy|INVALID:at_err|INVALID:unknown_map)
            printf '基带状态暂不可读或正忙（%s），请稍后再试' "${active_res#INVALID:}" ;;
        *)
            printf '当前没有可用的已注册蜂窝数据卡，无法切换蜂窝数据模式' ;;
    esac
}

act_data_mode_set() {
    local want="$1" quiet_led="${2:-0}"
    LAST_MODE_ERR_CODE=""
    LAST_MODE_ERR_MSG=""
    if [ "$want" = "wifi_only" ]; then
        if ! has_repeater_ssid; then
            log_msg "action[data_mode_wifi]: no upstream Wi-Fi SSID configured; refusing"
            mode_refuse "no_repeater_ssid" "尚未配置上级 Wi-Fi，请先扫描并连接上级 Wi-Fi" "$quiet_led"
            return $?
        fi
        [ "$quiet_led" = "1" ] || led_anim_start net double_yellow 20
        if ! apply_data_mode_internal "wifi_only"; then
            [ "$quiet_led" = "1" ] || led_anim_stop
            mode_refuse "${LAST_MODE_ERR_CODE:-apply_failed}" "${LAST_MODE_ERR_MSG:-应用 Wi-Fi 中继出口模式失败，请重试}" "$quiet_led"
            return $?
        fi
        [ "$quiet_led" = "1" ] || { led_anim_wait_min_sec 2; led_anim_stop; }
        return 0
    fi

    # want == cell_only: enforce valid non-VoWiFi data SIM hard gate!
    ensure_modem_radio_ready || true
    local st board valid_list count active_res="" cur_act="" cur_stack=""
    st="$(get_phys_status)"
    board="$(printf '%s' "$st" | jsonfilter -e '@.board_id' 2>/dev/null || true)"
    cur_act="$(get_live_active_card)"
    if [ -z "$board" ]; then
        log_msg "action[data_mode_cell]: board_id unavailable; refusing cell_only"
        mode_refuse "board_unavailable" "无法识别 SIM 硬件卡槽映射，请稍后再试" "$quiet_led"
        return $?
    fi
    active_res="$(check_active_data_card_status 4 || true)"
    case "$active_res" in
        INVALID:searching|INVALID:transport_err|INVALID:sim_busy|INVALID:at_err|INVALID:unknown_map|INVALID:switch_incomplete)
            log_msg "action[data_mode_cell]: transient modem/map state ($active_res); deferring without altering mode"
            mode_refuse "${active_res#INVALID:}" "$(describe_cell_refuse_reason "$active_res" "$cur_act")" "$quiet_led" "net_red"
            return $?
            ;;
    esac
    valid_list="$(get_valid_cards_list)"
    valid_list="$(filter_non_vowifi_cards "$board" "$valid_list")"
    count="$(count_words "$valid_list")"
    if [ "$count" -eq 0 ] && case "$active_res" in VALID:*) true ;; *) false ;; esac; then
        if [ -n "$cur_act" ] && ! is_card_vowifi_protected "$board" "$cur_act"; then
            valid_list="$cur_act"
            count="$(count_words "$valid_list")"
        fi
    fi
    if [ "$count" -eq 0 ]; then
        log_msg "action[data_mode_cell]: 0 eligible non-VoWiFi valid SIMs (active=$cur_act state=$active_res); refusing cell_only"
        mode_refuse "${active_res#INVALID:}" "$(describe_cell_refuse_reason "$active_res" "$cur_act")" "$quiet_led"
        return $?
    fi
    # Must validate that the ACTIVE card is NOT VoWiFi-protected, is registered, AND is not roaming-blocked!
    case "$active_res" in
        VALID:*)
            cur_stack="$(card_stack "$board" "$cur_act")"
            if [ -n "$cur_stack" ] && is_slot_roaming_blocked "$cur_stack"; then
                log_msg "action[data_mode_cell]: active card $cur_act (slot $cur_stack) roaming blocked (allow_roaming${cur_stack}=0); refusing cell_only"
                mode_refuse "roaming_disabled" "当前默认上网卡（$(card_label "$cur_act")）处于漫游网络且未开启「数据漫游」，无法蜂窝拨号；请先在「SIM 与蜂窝 → 单卡独立配置管理」开启该卡数据漫游" "$quiet_led"
                return $?
            fi
            # Billing-cycle cutoff: refuse, and never switch to another SIM automatically.
            if [ -n "$cur_stack" ] && is_slot_quota_blocked "$cur_stack"; then
                log_msg "action[data_mode_cell]: active card $cur_act (slot $cur_stack) over billing-cycle quota (auto cutoff); refusing cell_only without switching SIM"
                mode_refuse "quota_exceeded" "当前默认上网卡（$(card_label "$cur_act")）本周期流量已超额并自动断流；请提高套餐额度、清空/校准用量或手动切换其他 SIM 卡" "$quiet_led"
                return $?
            fi
            ;;
        *)
            local found_live=0 saw_roam_block=0 saw_quota_block=0 cand cand_stack
            for cand in $valid_list; do
                [ -n "$cand" ] || continue
                # Quota is per SIM slot and needs no AT: skip an over-quota slot
                # before selecting it instead of switching onto a card that cannot dial.
                cand_stack="$(card_stack "$board" "$cand")"
                if [ -n "$cand_stack" ] && is_slot_quota_blocked "$cand_stack"; then
                    saw_quota_block=1
                    log_msg "action[data_mode_cell]: candidate card $cand (slot $cand_stack) over billing-cycle quota"
                    continue
                fi
                safe_apply_data_card "$board" "$cand" || continue
                if is_active_data_card_valid_now; then
                    if [ -n "$cand_stack" ] && is_slot_roaming_blocked "$cand_stack"; then
                        saw_roam_block=1
                        log_msg "action[data_mode_cell]: candidate card $cand (slot $cand_stack) roaming blocked"
                        continue
                    fi
                    found_live=1
                    break
                fi
            done
            if [ "$found_live" != "1" ]; then
                if [ "$saw_roam_block" = "1" ]; then
                    log_msg "action[data_mode_cell]: eligible SIM(s) blocked by data roaming policy; refusing cell_only"
                    mode_refuse "roaming_disabled" "可用 SIM 卡处于漫游网络且未开启「数据漫游」，请先在「SIM 与蜂窝」开启数据漫游后再切换" "$quiet_led"
                    return $?
                fi
                if [ "$saw_quota_block" = "1" ]; then
                    log_msg "action[data_mode_cell]: eligible SIM(s) over billing-cycle quota (auto cutoff); refusing cell_only"
                    mode_refuse "quota_exceeded" "可用 SIM 卡本周期流量已超额并自动断流；请提高套餐额度、清空/校准用量或手动切换其他 SIM 卡" "$quiet_led"
                    return $?
                fi
                log_msg "action[data_mode_cell]: no eligible non-VoWiFi SIM registered live across [$valid_list]; refusing cell_only"
                mode_refuse "${active_res#INVALID:}" "$(describe_cell_refuse_reason "$active_res" "$cur_act")" "$quiet_led"
                return $?
            fi
            ;;
    esac
    [ "$quiet_led" = "1" ] || led_anim_start net double_yellow 25
    if ! apply_data_mode_internal "cell_only"; then
        [ "$quiet_led" = "1" ] || led_anim_stop
        mode_refuse "${LAST_MODE_ERR_CODE:-apply_failed}" "${LAST_MODE_ERR_MSG:-应用蜂窝数据出口模式失败，请重试}" "$quiet_led"
        return $?
    fi
    [ "$quiet_led" = "1" ] || { led_anim_wait_min_sec 2; led_anim_stop; }
    return 0
}

act_data_mode_toggle() {
    local quiet_led="${1:-0}" cur_mode sta_ssid
    cur_mode="$(get_current_data_mode)"
    if [ "$cur_mode" = "wifi_first" ]; then
        [ "$quiet_led" = "1" ] || led_anim_start net double_yellow 15
        if ! apply_dual_uplink_mode cell_first; then
            [ "$quiet_led" = "1" ] || led_anim_stop
            mode_refuse "apply_failed" "切换回流量卡优先模式失败，请重试" "$quiet_led"
            return $?
        fi
        [ "$quiet_led" = "1" ] || { led_anim_wait_min_sec 2; led_anim_stop; }
        led_notify_refresh
        return 0
    fi
    if [ "$cur_mode" = "cell_first" ]; then
        sta_ssid="$(uci -q get wireless.wwan_sta.ssid || true)"
        if [ -z "$sta_ssid" ]; then
            mode_refuse "no_sta_ssid" "尚未配置上级中继 Wi-Fi，请先在「无线中继」页面连接热点" "$quiet_led"
            return $?
        fi
        [ "$quiet_led" = "1" ] || led_anim_start net double_yellow 20
        if ! apply_dual_uplink_mode wifi_first; then
            [ "$quiet_led" = "1" ] || led_anim_stop
            mode_refuse "apply_failed" "切换至 Wi-Fi 中继优先模式失败，请重试" "$quiet_led"
            return $?
        fi
        [ "$quiet_led" = "1" ] || { led_anim_wait_min_sec 2; led_anim_stop; }
        led_notify_refresh
        return 0
    fi
    if [ "$cur_mode" != "wifi_only" ]; then
        act_data_mode_set wifi_only "$quiet_led"
        return $?
    fi
    if [ -e "$RUN/mu300/f50pro-switch-incomplete" ] && [ ! -d "$RUN/unisoc-data-sim-switch" ]; then
        log_msg "action[data_mode_toggle]: detected stale f50pro-switch-incomplete without active switch; running radio-on reconciliation"
        "$BIN/mobile-data" radio-on >/dev/null 2>&1 9>&- || true
    fi
    act_data_mode_set cell_only "$quiet_led"
}

act_tailscale_set() {
    local want="$1" quiet_led="${2:-0}"
    if [ "$want" = "off" ]; then
        log_msg "action[tailscale_off]: stopping tailscale"
        [ "$quiet_led" = "1" ] || led_flash "net_red" 2 140 120
        /etc/init.d/tailscale stop >/dev/null 2>&1 9>&- || true
    else
        log_msg "action[tailscale_on]: starting tailscale"
        [ "$quiet_led" = "1" ] || led_flash "net_blue" 2 140 120
        /etc/init.d/tailscale start >/dev/null 2>&1 9>&- || true
    fi
    led_notify_refresh
}

act_tailscale_toggle() {
    local quiet_led="${1:-0}"
    if pidof tailscaled >/dev/null 2>&1; then
        act_tailscale_set off "$quiet_led"
    else
        act_tailscale_set on "$quiet_led"
    fi
}

act_usbmgt_admin_set() {
    local want="$1" quiet_led="${2:-0}"
    if [ "$want" = "off" ]; then
        log_msg "action[usbmgt_admin_off]: blocking USB OOB host access to router admin (22/80/443)"
        uci set firewall.rule_usbmgt_admin.enabled='0'
        uci commit firewall
        /etc/init.d/firewall reload >/dev/null 2>&1 9>&- || true
        [ "$quiet_led" = "1" ] || led_flash "wifi_red" 2 140 120
    else
        log_msg "action[usbmgt_admin_on]: allowing USB OOB host access to router admin (22/80/443)"
        uci set firewall.rule_usbmgt_admin.enabled='1'
        uci commit firewall
        /etc/init.d/firewall reload >/dev/null 2>&1 9>&- || true
        [ "$quiet_led" = "1" ] || led_flash "wifi_green" 2 140 120
    fi
}

act_usbmgt_admin_toggle() {
    local quiet_led="${1:-0}" en
    en="$(uci -q get firewall.rule_usbmgt_admin.enabled || echo 1)"
    if [ "$en" = "0" ]; then
        act_usbmgt_admin_set on "$quiet_led"
    else
        act_usbmgt_admin_set off "$quiet_led"
    fi
}

act_system_switch() {
    log_msg "action[system_switch]: switching next boot to Android and rebooting"
    if [ -z "${MU300_SYSROOT:-}" ]; then
        /etc/init.d/f50pro-leds stop >/dev/null 2>&1 9>&- || true
        for l in wifi_red wifi_green wifi_blue net_red net_green net_blue sc27xx:red sc27xx:green sc27xx:blue; do
            [ -w "/sys/class/leds/$l/trigger" ] && echo none > "/sys/class/leds/$l/trigger" 2>/dev/null || true
            [ -w "/sys/class/leds/$l/brightness" ] && echo 0 > "/sys/class/leds/$l/brightness" 2>/dev/null || true
        done
        for step in 1 2 3; do
            echo 1 > /sys/class/leds/wifi_blue/brightness 2>/dev/null || true
            echo 1 > /sys/class/leds/net_blue/brightness 2>/dev/null || true
            if [ "$step" -lt 3 ]; then
                usleep 180000 2>/dev/null || true
                echo 0 > /sys/class/leds/wifi_blue/brightness 2>/dev/null || true
                echo 0 > /sys/class/leds/net_blue/brightness 2>/dev/null || true
                usleep 150000 2>/dev/null || true
            fi
        done
    fi
    "$BIN/mu300-next-boot" android || return 1
    sync
    setsid /bin/sh -c 'sleep 1; exec "$1"' _ "$REBOOT_BIN" </dev/null >/dev/null 2>&1 9>&- &
}

run_single_action() {
    local act="$1" quiet_led="${2:-0}" depth="${3:-0}"
    case "$act" in
        ''|none)
            log_msg "action[none]: no-op"
            ;;
        sim_switch_valid) act_sim_switch_valid "$quiet_led" ;;
        sim_probe)
            [ "$quiet_led" = "1" ] || led_flash "net_blue" 2 150 100
            if cmd_probe_sims >/dev/null; then
                [ "$quiet_led" = "1" ] || led_solid_brief "net_green" 500
            else
                log_msg "action[sim_probe]: probe failed"
                [ "$quiet_led" = "1" ] || led_flash "net_red" 2 200 150
                return 1
            fi
            ;;
        openclash_toggle) act_openclash_toggle "$quiet_led" ;;
        openclash_on) act_openclash_set on "$quiet_led" ;;
        openclash_off) act_openclash_set off "$quiet_led" ;;
        data_mode_toggle) act_data_mode_toggle "$quiet_led" ;;
        data_mode_wifi) act_data_mode_set wifi_only "$quiet_led" ;;
        data_mode_cell) act_data_mode_set cell_only "$quiet_led" ;;
        tailscale_toggle) act_tailscale_toggle "$quiet_led" ;;
        tailscale_on) act_tailscale_set on "$quiet_led" ;;
        tailscale_off) act_tailscale_set off "$quiet_led" ;;
        usbmgt_admin_toggle) act_usbmgt_admin_toggle "$quiet_led" ;;
        usbmgt_admin_on) act_usbmgt_admin_set on "$quiet_led" ;;
        usbmgt_admin_off) act_usbmgt_admin_set off "$quiet_led" ;;
        wifi_band_toggle)
            log_msg "action[wifi_band_toggle]: toggling Wi-Fi band"
            [ "$quiet_led" = "1" ] || led_flash "wifi_blue" 2 140 120
            "$BIN/mu300-wifi-band" toggle >/dev/null 2>&1 9>&- || true
            ;;
        nfc_toggle)
            log_msg "action[nfc_toggle]: toggling NFC"
            [ "$quiet_led" = "1" ] || led_flash "wifi_green" 2 140 120
            /usr/sbin/u30pro-nfc-control toggle >/dev/null 2>&1 9>&- || true
            ;;
        delay_1s) sleep 1 ;;
        delay_3s) sleep 3 ;;
        reboot)
            log_msg "action[reboot]: rebooting OpenWrt"
            led_flash "wifi_red net_red" 3 150 120
            sync
            setsid /bin/sh -c 'sleep 1; exec "$1"' _ "$REBOOT_BIN" </dev/null >/dev/null 2>&1 9>&- &
            ;;
        system_switch) act_system_switch ;;
        macro:*)
            if [ "$depth" -ge 1 ]; then
                log_msg "macro recursion blocked: $act"
                return 0
            fi
            run_macro "${act#macro:}"
            ;;
        *)
            log_msg "unknown action: $act"
            return 1
            ;;
    esac
}

run_macro() {
    local mid="$1"
    # Validate macro section ID
    case "$mid" in ''|*[!a-zA-Z0-9_]*) log_msg "invalid macro id: $mid"; return 1 ;; esac
    local mtype mname mmode mcolor
    mtype="$(uci -q get "f50pro_keys.$mid" || true)"
    if [ "$mtype" != "macro" ]; then
        log_msg "macro not found: $mid"
        led_flash "wifi_red net_red" 2 180 120
        return 1
    fi
    mname="$(uci -q get "f50pro_keys.$mid.name" || echo "$mid")"
    mmode="$(uci -q get "f50pro_keys.$mid.mode" || echo steps)"
    mcolor="$(uci -q get "f50pro_keys.$mid.led_color" || echo blue)"
    log_msg "macro[$mid]: running '$mname' (mode=$mmode)"

    case "$mcolor" in
        red|green|blue|yellow|cyan|purple|white) led_flash_color both "$mcolor" 2 140 100 ;;
        none)  ;;
    esac

    local macro_failed=0
    if [ "$mmode" = "shell" ]; then
        local script macro_log
        script="$(uci -q get "f50pro_keys.$mid.shell" || true)"
        if [ -n "$script" ]; then
            ensure_keys_run_dir || true
            macro_log="$KEYS_RUN_DIR/macro-last.log"
            log_msg "macro[$mid]: executing custom shell (60s process-group timeout guard)"
            ( umask 077; exec setsid /bin/sh -c "$script" >"$macro_log" 2>&1 9>&- ) &
            local spid=$! w=0
            while kill -0 "$spid" 2>/dev/null && [ "$w" -lt 60 ]; do
                sleep 1; w=$((w + 1))
            done
            if kill -0 "$spid" 2>/dev/null; then
                kill -TERM "-$spid" 2>/dev/null || kill -TERM "$spid" 2>/dev/null || true
                sleep 1
                kill -KILL "-$spid" 2>/dev/null || kill -KILL "$spid" 2>/dev/null || true
                log_msg "macro[$mid]: shell timed out after 60s and process group was killed"
                macro_failed=1
            else
                if ! wait "$spid" 2>/dev/null; then
                    log_msg "macro[$mid]: shell exited non-zero"
                    macro_failed=1
                fi
            fi
        fi
    else
        local steps step
        steps="$(uci -q get "f50pro_keys.$mid.steps" || true)"
        for step in $steps; do
            log_msg "macro[$mid]: step -> $step"
            if ! run_single_action "$step" 1 1; then
                log_msg "macro[$mid]: step '$step' failed; aborting remaining steps"
                macro_failed=1
                break
            fi
        done
    fi
    if [ "$macro_failed" = "0" ]; then
        ensure_keys_run_dir || true
        printf '%s\n' "$mid" > "$KEYS_RUN_DIR/last-macro.tmp" && mv -f "$KEYS_RUN_DIR/last-macro.tmp" "$KEYS_RUN_DIR/last-macro"
        log_msg "macro[$mid]: completed '$mname'"
        led_notify_refresh
    else
        log_msg "macro[$mid]: finished with errors '$mname'"
        led_flash "wifi_red net_red" 2 180 120
        return 1
    fi
}

resolve_gesture_led() {
    local g="$1" col=""
    col="$(uci -q get "f50pro_keys.bindings.${g}_led" || echo auto)"
    case "$col" in
        auto|red|green|blue|yellow|cyan|purple|white|none) printf '%s' "$col" ;;
        *) printf '%s' "auto" ;;
    esac
}

run_gesture_with_led() {
    local g="$1" act="$2" gled="" quiet="0"
    gled="$(resolve_gesture_led "$g")"
    case "$gled" in
        auto) quiet="0" ;;
        none) quiet="1" ;;
        red|green|blue|yellow|cyan|purple|white)
            led_flash_color both "$gled" 2 140 100
            quiet="1"
            ;;
    esac
    run_single_action "$act" "$quiet" 0
    led_notify_refresh
}

resolve_gesture_action() {
    local g="$1" act=""
    # Layer 0 hard isolation: long press NEVER consults user UCI!
    if [ "$g" = "long" ]; then
        printf '%s' "system_switch"
        return 0
    fi
    act="$(uci -q get "f50pro_keys.bindings.$g" || true)"
    if [ -z "$act" ]; then
        case "$g" in
            short1) act="sim_switch_valid" ;;
            short2) act="openclash_toggle" ;;
            short3) act="data_mode_toggle" ;;
            short4) act="none" ;;
            *)      act="none" ;;
        esac
    fi
    printf '%s' "$act"
}

ensure_uplink_guard_state() {
    local cur_mode nft_out="" need_heal=0
    if [ -x /opt/mu300/bin/f50pro-security-sync ] && command -v nft >/dev/null 2>&1; then
        if [ -e /var/run/f50pro-security.pending ] ||
           ! nft list set inet f50pro_guest_guard trusted_macs >/dev/null 2>&1 ||
           ! nft list set bridge f50pro_guest_bridge trusted_macs >/dev/null 2>&1; then
            /opt/mu300/bin/f50pro-security-sync --devices-only >/dev/null 2>&1 || true
        fi
    fi
    cur_mode="$(get_current_data_mode)"
    case "$cur_mode" in
        wifi_only|cell_only) ;;
        wifi_first|cell_first)
            reconcile_dual_uplink_ipv6 "" ""
            return 0
            ;;
        *) return 0 ;;
    esac
    command -v nft >/dev/null 2>&1 || return 0
    nft_out="$(nft list table inet f50pro_uplink_guard 2>/dev/null || true)"
    if [ "$cur_mode" = "wifi_only" ]; then
        case "$nft_out" in
            *'iifname "sipa_eth*"'*) ;;
            *) need_heal=1 ;;
        esac
    elif [ "$cur_mode" = "cell_only" ]; then
        case "$nft_out" in
            *'iifname "phy0-sta0"'*) ;;
            *) need_heal=1 ;;
        esac
    fi
    [ "$need_heal" = "1" ] || return 0
    if acquire_lock; then
        cur_mode="$(get_current_data_mode)"
        case "$cur_mode" in
            wifi_only)
                log_msg "uplink-guard: detected missing/stale guard in wifi_only; re-applying"
                apply_uplink_guard wifi_only || true
                clear_sipa_default_routes
                ;;
            cell_only)
                log_msg "uplink-guard: detected missing/stale guard in cell_only; re-applying"
                apply_uplink_guard cell_only || true
                clear_sta_default_routes
                ;;
        esac
        release_lock
    fi
}

_reconcile_boot_mode_and_profile() {
    local m="${1:-$(get_current_data_mode)}" write_mode_file="${2:-0}"
    read_switch_policy
    case "$m" in
        wifi_only|cell_only)
            if [ "$write_mode_file" = "1" ]; then
                local mdir mtmp
                mdir="$(dirname "$MODE_FILE")"
                mtmp="${MODE_FILE}.tmp.$$"
                mkdir -p "$mdir" 2>/dev/null || true
                printf '%s\n' "$m" > "$mtmp" && mv -f "$mtmp" "$MODE_FILE"
            fi
            apply_uplink_guard "$m" || true
            ;;
        *)
            reconcile_dual_uplink_ipv6 "" ""
            ;;
    esac
    if [ "$m" = "cell_only" ]; then
        if [ "$UPLINK_SWITCH_MODE" = "exclusive_5g" ]; then
            apply_cell_wifi_profile || true
        else
            iw dev phy0-sta0 set power_save on >/dev/null 2>&1 || true
        fi
    fi
}

reconcile_persisted_mode_with_uci() {
    # After a sudden power cut between `uci commit network` and writing $MODE_FILE,
    # trust committed UCI so 97-f50pro-data-mode never strips routes of the real uplink.
    route_lock_acquire || return 0
    local wan_dis wan_auto wwan_def uci_mode saved
    wan_dis="$(uci -q get network.wan.disabled || echo 0)"
    wan_auto="$(uci -q get network.wan.auto || echo 1)"
    wwan_def="$(uci -q get network.wwan.defaultroute || echo 1)"
    if [ "$wan_dis" = "1" ] || [ "$wan_auto" = "0" ]; then
        uci_mode="wifi_only"
    elif [ "$wwan_def" = "0" ]; then
        uci_mode="cell_only"
    else
        uci_mode="dual"
    fi
    saved="$(cat "$MODE_FILE" 2>/dev/null || true)"
    # Legacy interrupted wifi_only -> cell_only preparation persisted both
    # defaults at metric 10. Neither supported dual mode writes that pair.
    # Preserve the old exclusive intent, never infer it from metrics alone.
    if [ "$saved" = wifi_only ] && [ "$uci_mode" = dual ] &&
       [ "$(uci -q get network.wan.metric || true)" = 10 ] &&
       [ "$(uci -q get network.wwan.metric || true)" = 10 ]; then
        if uci set network.wan.auto='0' && uci commit network; then
            log_msg "boot-check: restored wifi_only after interrupted cellular preparation"
        else
            log_msg "boot-check: WARN could not persist wifi_only recovery; keeping exclusive guard"
        fi
        route_lock_release
        ifdown wan >/dev/null 2>&1 9>&- || true
        ifdown wan6 >/dev/null 2>&1 9>&- || true
        return 0
    fi
    if [ "$uci_mode" = "dual" ]; then
        if [ -f "$MODE_FILE" ]; then
            rm -f "$MODE_FILE" 2>/dev/null || true
            log_msg "boot-check: removed stale $MODE_FILE ($saved) disagreeing with dual-uplink UCI"
        fi
    elif [ "$saved" != "$uci_mode" ]; then
        local mdir mtmp
        mdir="$(dirname "$MODE_FILE")"
        mtmp="${MODE_FILE}.tmp.$$"
        mkdir -p "$mdir" 2>/dev/null || true
        if printf '%s\n' "$uci_mode" > "$mtmp" && mv -f "$mtmp" "$MODE_FILE"; then
            log_msg "boot-check: reconciled $MODE_FILE ($saved -> $uci_mode) from UCI"
        else
            rm -f "$mtmp" 2>/dev/null || true
        fi
    fi
    route_lock_release
}

cmd_boot_check() {
    local init_mode wan_auto w=0 warmed=0
    if { [ -e /etc/unisoc-modem/cards/switch-journal.json ] || [ -e "$RUN/f50pro-card-profile.stopped" ]; } &&
       [ ! -d "$RUN/unisoc-data-sim-switch" ] && [ -x "$BIN/f50pro-card-profile" ]; then
        "$BIN/f50pro-card-profile" reconcile >/dev/null 2>&1 9>&- || true
    fi
    reconcile_persisted_mode_with_uci
    init_mode="$(get_current_data_mode)"
    case "$init_mode" in
        wifi_only)
            apply_uplink_guard wifi_only || true
            clear_sipa_default_routes
            ;;
        cell_only)
            apply_uplink_guard cell_only || true
            set_sipa_ra_defrtr 1
            clear_sta_default_routes
            ;;
        *)
            reconcile_dual_uplink_ipv6 "" ""
            ;;
    esac
    wan_auto="$(uci -q get network.wan.auto || echo 1)"
    if [ ! -e "$RUN/mu300-dual-radio-ready" ]; then
        warmed=1
        if [ "$wan_auto" = "0" ]; then
            # Booting in exclusive wifi_only mode: netifd does not start wan, so explicitly warm up
            # modem RF (standby/signal/SMS/SIM-ready only, zero cellular PDP dial or traffic).
            ensure_modem_radio_ready || true
        else
            while [ "$w" -lt 30 ] && [ ! -e "$RUN/mu300-dual-radio-ready" ]; do
                w=$((w + 1))
                sleep 1
            done
            [ -e "$RUN/mu300-dual-radio-ready" ] || ensure_modem_radio_ready || true
        fi
    fi
    [ "$warmed" = "1" ] && sleep 3
    ensure_data_sim_actual_marker

    local st board valid_list count cur_mode active_res active_rc=0
    st="$(get_phys_status)"
    board="$(printf '%s' "$st" | jsonfilter -e '@.board_id' 2>/dev/null || true)"
    valid_list="$(get_valid_cards_list)"
    [ -n "$board" ] && valid_list="$(filter_non_vowifi_cards "$board" "$valid_list")"
    count="$(count_words "$valid_list")"

    active_res="$(check_active_data_card_status 4)" || active_rc=$?
    case "$active_res" in
        VALID:*)
            [ "$count" -gt 0 ] || count=1
            ;;
        INVALID:searching|INVALID:transport_err|INVALID:sim_busy|INVALID:at_err|INVALID:unknown_map|INVALID:switch_incomplete)
            cur_mode="$(get_current_data_mode)"
            _reconcile_boot_mode_and_profile "$cur_mode" 0
            log_msg "boot-check: transient modem/map state ($active_res); keeping current data mode=$cur_mode with guard/profile reconciled"
            return 0
            ;;
        *)
            if [ "$count" -gt 0 ]; then
                cur_mode="$(get_current_data_mode)"
                if [ "$cur_mode" = "cell_only" ]; then
                    sleep 8
                    active_res="$(check_active_data_card_status 4 || true)"
                    case "$active_res" in
                        VALID:*) ;;
                        INVALID:searching|INVALID:transport_err|INVALID:sim_busy|INVALID:at_err|INVALID:unknown_map|INVALID:switch_incomplete)
                            _reconcile_boot_mode_and_profile "$cur_mode" 0
                            log_msg "boot-check: modem still initializing ($active_res); preserving cell_only with guard/profile reconciled"
                            return 0
                            ;;
                        *)
                            # Try switching to an eligible non-VoWiFi cached alternative BEFORE abandoning cellular!
                            local recovered=0 saw_transient=0 cand cand_res=""
                            if [ -n "$board" ]; then
                                for cand in $valid_list; do
                                    [ -n "$cand" ] || continue
                                    if safe_apply_data_card "$board" "$cand"; then
                                        cand_res="$(check_active_data_card_status 4 || true)"
                                        case "$cand_res" in
                                            VALID:*)
                                                log_msg "boot-check: recovered cellular data onto eligible card $cand"
                                                ifup wan >/dev/null 2>&1 9>&- || true
                                                recovered=1
                                                break
                                                ;;
                                            INVALID:searching|INVALID:transport_err|INVALID:sim_busy|INVALID:at_err|INVALID:unknown_map|INVALID:switch_incomplete)
                                                saw_transient=1
                                                log_msg "boot-check: alternative card $cand transient ($cand_res); deferring fallback"
                                                ;;
                                        esac
                                    else
                                        saw_transient=1
                                    fi
                                done
                            fi
                            if [ "$recovered" != "1" ]; then
                                local bwan_st="" bwan_up="false" bwan_pending="false"
                                bwan_st="$(ubus -t 3 call network.interface.wan status 2>/dev/null || true)"
                                bwan_up="$(printf '%s' "$bwan_st" | jsonfilter -e '@.up' 2>/dev/null || echo false)"
                                bwan_pending="$(printf '%s' "$bwan_st" | jsonfilter -e '@.pending' 2>/dev/null || echo false)"
                                if [ "$saw_transient" = "0" ] && is_wwan_routable_now && [ "$bwan_up" != "true" ] && [ "$bwan_pending" != "true" ]; then
                                    log_msg "boot-check: active data SIM invalid after boot ($active_res), no alternative registered, repeater routable; falling back to wifi_only"
                                    apply_data_mode_internal "wifi_only" || log_msg "boot-check: WARN wifi_only fallback failed"
                                else
                                    _reconcile_boot_mode_and_profile "$cur_mode" 0
                                    log_msg "boot-check: active data SIM not ready after boot ($active_res, transient=$saw_transient); preserving mode to avoid stranding"
                                fi
                                return 0
                            fi
                            ;;
                    esac
                fi
            fi
            ;;
    esac

    if [ "$count" -eq 0 ]; then
        local cwan_st="" cwan_up="false" cwan_pending="false"
        cwan_st="$(ubus -t 3 call network.interface.wan status 2>/dev/null || true)"
        cwan_up="$(printf '%s' "$cwan_st" | jsonfilter -e '@.up' 2>/dev/null || echo false)"
        cwan_pending="$(printf '%s' "$cwan_st" | jsonfilter -e '@.pending' 2>/dev/null || echo false)"
        if is_wwan_routable_now && [ "$cwan_up" != "true" ] && [ "$cwan_pending" != "true" ]; then
            log_msg "boot-check: 0 valid non-VoWiFi SIMs detected and repeater routable; enforcing default wifi_only mode"
            apply_data_mode_internal "wifi_only" || log_msg "boot-check: WARN wifi_only fallback failed"
        else
            cur_mode="$(get_current_data_mode)"
            _reconcile_boot_mode_and_profile "$cur_mode" 0
            log_msg "boot-check: 0 valid non-VoWiFi SIMs detected; preserving current mode to avoid stranding"
        fi
    else
        cur_mode="$(get_current_data_mode)"
        _reconcile_boot_mode_and_profile "$cur_mode" 1
        case "$cur_mode" in
            cell_only|cell_first|wifi_first)
                ensure_cellular_wan_up "boot-check"
                ;;
        esac
        log_msg "boot-check: valid non-VoWiFi SIMs present (count=$count), current mode=$cur_mode (switch_mode=$UPLINK_SWITCH_MODE)"
    fi
}

cmd_refresh_qos() {
    read_switch_policy
    if [ "$(get_current_data_mode)" != "cell_only" ] || [ "$UPLINK_SWITCH_MODE" != "exclusive_5g" ]; then
        read_sim_qos_snapshot
        return 0
    fi
    local prev_band prev_ht prev_ch
    prev_band="$(uci -q get wireless.radio0.band || true)"
    prev_ht="$(uci -q get wireless.radio0.htmode || true)"
    prev_ch="$(uci -q get wireless.radio0.channel || true)"
    read_sim_qos_snapshot
    if [ "$CELL_WIFI_BAND" != "$prev_band" ] || [ "$CELL_WIFI_HTMODE" != "$prev_ht" ] || \
       [ "$CELL_WIFI_CHANNEL" != "$prev_ch" ] || iw dev phy0-sta0 info >/dev/null 2>&1 || ! iw dev phy0-ap0 info >/dev/null 2>&1; then
        log_msg "refresh-qos: adapting SIM AP profile ${prev_band}/${prev_ht}/ch=${prev_ch} -> ${CELL_WIFI_BAND}/${CELL_WIFI_HTMODE}/ch=${CELL_WIFI_CHANNEL} (rat=${CELL_QOS_RAT} qos=${CELL_QOS_DL}/${CELL_QOS_UL}Mbps)"
        apply_cell_wifi_profile --reuse-qos
    else
        log_msg "refresh-qos: SIM QoS=${CELL_QOS_DL}/${CELL_QOS_UL}Mbps (rat=${CELL_QOS_RAT}), AP already optimal (${prev_band}/${prev_ht}/ch=${prev_ch})"
    fi
}

ensure_tailscale_dataplane_up() {
    # Recover from netifd tearing down tailscale0 (proto='none') after network reload/restart,
    # which leaves tailscaled Running while stripping IPv4 addr and table 52 routes.
    [ -x /etc/init.d/tailscale ] && pidof tailscaled >/dev/null 2>&1 || return 0
    local ts_state now_ts last_ts stamp="/run/f50pro-ts-heal.stamp"
    ts_state="$(tailscale status --json 2>/dev/null | jsonfilter -e '@.BackendState' 2>/dev/null || true)"
    [ "$ts_state" = "Running" ] || return 0
    if [ -n "$(ip -4 addr show dev tailscale0 2>/dev/null)" ] && [ -n "$(ip -4 route show table 52 2>/dev/null)" ]; then
        return 0
    fi
    now_ts="$(date +%s 2>/dev/null || echo 0)"
    last_ts="$(cat "$stamp" 2>/dev/null || echo 0)"
    case "$last_ts" in ''|*[!0-9]*) last_ts=0 ;; esac
    if [ "$now_ts" -gt 0 ] && [ "$last_ts" -gt 0 ] && [ $((now_ts - last_ts)) -lt 120 ]; then
        return 0
    fi
    printf '%s\n' "$now_ts" > "$stamp" 2>/dev/null || true
    log_msg "standby-guard: tailscaled Running but tailscale0 IPv4/table-52 missing; restarting tailscale"
    /etc/init.d/tailscale restart >/dev/null 2>&1 9>&- || true
}

cmd_standby_guard() {
    # Dual-mode adaptive & hot-standby guardian:
    # - In wifi_only: Wi-Fi repeater uses Profile B; SIM RF stays hot-standby (auto-recovers on CP reset).
    # - In cell_only: SIM uses Profile A (auto-adapts Wi-Fi band/width to live SIM QoS/RAT); repeater stays clean standby.
    trap 'release_lock; exit 0' INT TERM

    if acquire_lock; then
        cmd_boot_check || true
        release_lock
    else
        sleep 5
        if acquire_lock; then
            cmd_boot_check || true
            release_lock
        fi
    fi

    local last_at_check=0 last_qos_check=0 now_ts cur_mode slot cfun_out sg_wan_st sg_up sg_pending sg_auto
    while true; do
        sleep 45 &
        wait "$!" || exit 0

        # Never interfere while SIM switch or modem lock apply is running
        [ ! -d /run/unisoc-data-sim-switch ] && [ ! -d /run/unisoc-modem-lock-apply ] || continue
        ensure_uplink_guard_state
        ensure_tailscale_dataplane_up

        if [ -e "$RUN/mu300/f50pro-switch-incomplete" ] && [ ! -d "$RUN/unisoc-data-sim-switch" ]; then
            log_msg "standby-guard: detected stale f50pro-switch-incomplete without active switch; reconciling via radio-on"
            if acquire_lock; then
                if "$BIN/mobile-data" radio-on >/dev/null 2>&1 9>&- && [ ! -e "$RUN/mu300/f50pro-switch-incomplete" ]; then
                    cmd_boot_check || true
                fi
                release_lock
            fi
        fi

        cur_mode="$(get_current_data_mode)"
        now_ts="$(date +%s)"

        case "$cur_mode" in
            cell_only|cell_first|wifi_first)
                if [ "$(uci -q get network.wan.auto || echo 1)" = "1" ] &&
                   [ "$(uci -q get network.wan.disabled || echo 0)" != "1" ] &&
                   [ ! -e "$RUN/mu300-mobile-data-manual-down" ] &&
                   [ ! -e /run/mu300-mobile-data-manual-down ] &&
                   [ ! -e "$RUN/mu300/f50pro-switch-incomplete" ]; then
                    sg_wan_st="$(ubus -t 2 call network.interface.wan status 2>/dev/null || true)"
                    sg_up="$(printf '%s' "$sg_wan_st" | jsonfilter -e '@.up' 2>/dev/null || echo true)"
                    sg_pending="$(printf '%s' "$sg_wan_st" | jsonfilter -e '@.pending' 2>/dev/null || echo false)"
                    sg_auto="$(printf '%s' "$sg_wan_st" | jsonfilter -e '@.autostart' 2>/dev/null || echo true)"
                    if [ "$sg_up" = "false" ] && [ "$sg_pending" = "false" ] && [ "$sg_auto" = "false" ]; then
                        if acquire_lock; then
                            ensure_cellular_wan_up "standby-guard"
                            release_lock
                        fi
                    fi
                fi
                if [ "$cur_mode" = "cell_only" ] && [ $((now_ts - last_qos_check)) -ge 120 ]; then
                    last_qos_check="$now_ts"
                    if acquire_lock; then
                        cmd_refresh_qos || true
                        release_lock
                    fi
                fi
                continue
                ;;
        esac
        [ "$cur_mode" = "wifi_only" ] || continue

        # wifi_only mode: keep SIM RF in hot-standby
        slot="$(cat "$RUN/mu300-data-sim-actual" 2>/dev/null || uci -q get unisoc_modem.main.data_sim || echo 1)"
        case "$slot" in 0|1) ;; *) slot=1 ;; esac

        if [ -x "$BIN/mu300-radio-allowed" ] && ! "$BIN/mu300-radio-allowed" "$slot" >/dev/null 2>&1; then
            continue
        fi

        if [ ! -e "$RUN/mu300-dual-radio-ready" ]; then
            if acquire_lock; then
                ensure_modem_radio_ready || true
                release_lock
            fi
            continue
        fi

        # Periodically verify real modem CFUN state (immune to stale registration cache or CP reset)
        [ $((now_ts - last_at_check)) -ge 180 ] || continue
        last_at_check="$now_ts"

        cfun_out="$(at_query_slot "$slot" 'AT+CFUN?' 3 || true)"
        case "$cfun_out" in
            *'+CFUN: 1'*) ;;
            *'+CFUN: 0'*|*'+CFUN: 2'*|*'+CFUN: 4'*)
                log_msg "standby-guard: detected modem RF off ($cfun_out, slot $slot) in wifi_only; restoring RF standby"
                if acquire_lock; then
                    if [ "$(get_current_data_mode)" = "wifi_only" ]; then
                        "$BIN/mobile-data" radio-on >/dev/null 2>&1 9>&- || true
                    fi
                    release_lock
                fi
                ;;
        esac
    done
}

cmd_status() {
    local cur_mode oc_en oc_run ts_run usb_adm active_card st board vw_cards vw_prot allow_partial=0
    cur_mode="$(get_current_data_mode)"
    oc_en="$(uci -q get openclash.config.enable || echo 0)"
    oc_run="$(ps w | grep '/etc/openclash/clash' | grep -v grep | wc -l)"
    ts_run="$(pidof tailscaled >/dev/null 2>&1 && echo 1 || echo 0)"
    usb_adm="$(uci -q get firewall.rule_usbmgt_admin.enabled || echo 1)"
    st="$(get_phys_status)"
    board="$(printf '%s' "$st" | jsonfilter -e '@.board_id' 2>/dev/null || true)"
    active_card="$(get_active_card)"
    vw_cards="$(get_vowifi_active_cards)"
    vw_prot=""
    [ -n "$board" ] && vw_prot="$(get_vowifi_protected_cards "$board")"
    is_vowifi_may_depend_on_wan && allow_partial=1
    ucode -e '
import * as fs from "fs";
function parse_int_list(s) {
    let out = [];
    for (let tok in split(trim(s || ""), /[[:space:]]+/)) {
        if (match(tok, /^[0-9]+$/)) push(out, int(tok));
    }
    return out;
}
function safe_json_file(path) {
    let raw = fs.readfile(path);
    if (!raw || !length(trim(raw))) return null;
    try { return json(raw); } catch(e) { return null; }
}
let sim_cache = safe_json_file(ARGV[8]);
let sim_qos = safe_json_file(ARGV[9]);
let cur_board = trim(ARGV[10] || "");
let cur_prot = parse_int_list(ARGV[7]);
let cur_prot_set = {};
for (let p in cur_prot) cur_prot_set["" + p] = true;

// Unified cache-validity decision matching read_cached_valid_cards()!
let cache_age_sec = null;
let cache_valid = false;
let cache_reason = "missing";
if (!fs.stat(ARGV[8])) {
    cache_reason = "missing";
} else if (!sim_cache || type(sim_cache) != "object" || type(sim_cache.valid_cards) != "array") {
    cache_reason = "corrupt";
} else if (cur_board != "" && ("" + sim_cache.board_id) != cur_board) {
    cache_reason = "board_mismatch";
} else if (type(sim_cache.vowifi_protected_cards) != "array") {
    cache_reason = "legacy_schema";
} else {
    let age = time() - int(sim_cache.checked_at || 0);
    cache_age_sec = age;
    if (age < 0 || age > 86400) {
        cache_reason = "expired";
    } else {
        let released = false;
        for (let old_c in sim_cache.vowifi_protected_cards) {
            if (!cur_prot_set["" + old_c]) released = true;
        }
        if (released) {
            cache_reason = "reservation_changed";
        } else if (sim_cache.partial === true && ARGV[11] != "1") {
            cache_reason = "partial_stale";
        } else {
            cache_valid = true;
            cache_reason = "ok";
        }
    }
}

let probe_raw = safe_json_file(ARGV[12]);
let probe_running = false;
let probe_state = null;
if (probe_raw && type(probe_raw) == "object" && probe_raw.running === true) {
    let p = int(probe_raw.pid || 0);
    if (p > 0 && fs.stat("/proc/" + p)) {
        probe_running = true;
        probe_state = probe_raw;
    }
}

let ac = match(ARGV[5] || "", /^[0-9]+$/) ? int(ARGV[5]) : null;
let payload = {
    ok: 1,
    data_mode: ARGV[0] || "unknown",
    openclash_enabled: (ARGV[1] == "1"),
    openclash_running: (int(ARGV[2] || "0") > 0),
    tailscale_running: (ARGV[3] == "1"),
    usbmgt_admin_enabled: (ARGV[4] != "0"),
    active_card: ac,
    vowifi_cards: parse_int_list(ARGV[6]),
    vowifi_protected_cards: cur_prot,
    probe_running: probe_running,
    probe_state: probe_state,
    cache_age_sec: cache_age_sec,
    cache_valid: cache_valid,
    cache_expired: !cache_valid,
    cache_reason: cache_reason,
    cache_partial: !!(sim_cache && sim_cache.partial === true),
    sim_cache: sim_cache,
    sim_qos: sim_qos
};
print(sprintf("%J\n", payload));
' "$cur_mode" "$oc_en" "$oc_run" "$ts_run" "$usb_adm" "$active_card" "$vw_cards" "$vw_prot" "$STATE_FILE" "$QOS_FILE" "$board" "$allow_partial" "$PROBE_STATE_FILE"
}

# A network reload may legitimately be a no-op after a round trip through
# cell_only. Its manual STA flush and metric-10 route are invisible to netifd.
# Only touch F50's main-table defaults. A foreign route at the target metric
# must never be displaced. Keep a working default until its replacement exists.
default_owner() {
    local routes
    routes="$(ip -4 route show default 2>/dev/null)" || return 1
    printf '%s\n' "$routes" | awk -v m="$1" '
        $1 == "default" {
            dev=""; via="-"; metric=0
            for (i=2; i<=NF; i++) {
                if ($i=="dev") dev=$(i+1)
                if ($i=="via") via=$(i+1)
                if ($i=="metric") metric=$(i+1)
            }
            if (metric==m) {
                if (++count>1 || !dev || /nexthop|linkdown/) exit 1
                print dev,via
            }
        }'
}

managed_primary_metric() {
    local owner
    owner="$(default_owner 10)" || return 1
    case "$owner" in
        ""|"phy0-sta0 "*) return 0 ;;
        *) printf '%s\n' "$owner" | grep -Eq '^sipa_eth[0-9]+ -$' ;;
    esac
}

ensure_uplink_v4() {
    local dev="$1" metric="$2" gw="${3:--}" owner
    owner="$(default_owner "$metric")" || return 1
    [ "$owner" != "$dev $gw" ] || return 0
    case "$owner" in
        ""|"phy0-sta0 "*|"$dm_wan_dev -") ;;
        *) return 1 ;;
    esac
    if [ "$gw" = "-" ]; then
        ip -4 route replace default dev "$dev" metric "$metric" 2>/dev/null || return 1
    else
        ip -4 route replace default via "$gw" dev "$dev" metric "$metric" 2>/dev/null || return 1
    fi
    owner="$(default_owner "$metric")" && [ "$owner" = "$dev $gw" ]
}

# Each managed device alternates between primary (10) and its standby
# metric ($3). Delete only the obsolete one after verifying the new route.
prune_uplink_v4() {
    local dev="$1" keep="$2" old="$3" owner
    owner="$(default_owner "$keep")" && [ "${owner%% *}" = "$dev" ] || return 1
    if [ "$keep" = "$old" ]; then old=10; fi
    owner="$(default_owner "$old")" || return 1
    [ "${owner%% *}" = "$dev" ] || return 0
    ip -4 route del default dev "$dev" metric "$old" 2>/dev/null || return 1
    owner="$(default_owner "$old")" && [ "${owner%% *}" != "$dev" ]
}

DUAL_DEVICE=""
DUAL_FALLBACK=false

# Called under the route lock with the values read by settle_dual_v4.
repair_dual_v4() {
    local selected owner
    [ "$(get_current_data_mode)" = "$want_mode" ] || return 1
    [ "$(cat "$UPLINK_GEN_FILE" 2>/dev/null)" = "$dm_gen" ] || return 1
    # Install the standby metric before switching metric 10 to its new owner.
    if [ "$wwan_m" = 40 ] && [ -n "$sta_gw" ]; then
        ensure_uplink_v4 phy0-sta0 "$wwan_m" "$sta_gw" || return 1
    fi
    if [ -n "$dm_wan_dev" ]; then
        ensure_uplink_v4 "$dm_wan_dev" "$wan_m" || return 1
    fi
    if [ "$wwan_m" = 10 ] && [ -n "$sta_gw" ]; then
        ensure_uplink_v4 phy0-sta0 "$wwan_m" "$sta_gw" || return 1
    fi
    if [ -n "$dm_wan_dev" ]; then
        prune_uplink_v4 "$dm_wan_dev" "$wan_m" 50 || return 1
    fi
    if [ -n "$sta_gw" ]; then
        prune_uplink_v4 phy0-sta0 "$wwan_m" 40 || return 1
    fi
    # L3 lookup only; sends no packet. Do not infer the actual path from UCI.
    selected="$(ip -4 route get 223.5.5.5 2>/dev/null)" || return 1
    selected="$(printf '%s\n' "$selected" | awk 'NR==1 {for(i=1;i<NF;i++) if($i=="dev")print $(i+1)}')"
    if [ -n "$sta_gw" ] && { [ "$want_mode" = wifi_first ] || [ -z "$dm_wan_dev" ]; }; then
        [ "$selected" = phy0-sta0 ] || return 1
        owner="$(default_owner "$wwan_m")" && [ "$owner" = "$selected $sta_gw" ] || return 1
    else
        [ -n "$dm_wan_dev" ] && [ "$selected" = "$dm_wan_dev" ] || return 1
        owner="$(default_owner "$wan_m")" && [ "$owner" = "$selected -" ] || return 1
    fi
    DUAL_DEVICE="$selected"
}

# Use the current association and DHCP data, never the saved gateway of a
# previous AP. Returning 2 means the association or DHCP may still be settling.
settle_dual_v4() {
    local wan sta link addr sta_gw="" dm_wan_dev="" rc=0
    wan="$(ubus -t 2 call network.interface.wan status 2>/dev/null)" || return 2
    case "$(printf '%s' "$wan" | jsonfilter -e '@.up' 2>/dev/null)" in
        true)
            dm_wan_dev="$(printf '%s' "$wan" | jsonfilter -e '@.l3_device' 2>/dev/null)" || return 2
            printf '%s\n' "$dm_wan_dev" | grep -Eq '^sipa_eth[0-9]+$' || return 1
            addr="$(printf '%s' "$wan" | jsonfilter -e '@["ipv4-address"][0].address' 2>/dev/null || true)"
            [ -n "$addr" ] || dm_wan_dev=""
            ;;
        false) ;;
        *) return 2 ;;
    esac
    link="$(iw dev phy0-sta0 link 2>/dev/null || true)"
    case "$link" in
        *"Connected to "*)
            sta="$(ubus -t 2 call "network.interface.$sta_net" status 2>/dev/null)" || return 2
            [ "$(printf '%s' "$sta" | jsonfilter -e '@.up' 2>/dev/null)" = true ] || return 2
            [ "$(printf '%s' "$sta" | jsonfilter -e '@.l3_device' 2>/dev/null)" = phy0-sta0 ] || return 1
            addr="$(printf '%s' "$sta" | jsonfilter -e '@["ipv4-address"][0].address' 2>/dev/null)" || return 2
            [ -n "$addr" ] || return 2
            ip -4 addr show dev phy0-sta0 2>/dev/null | awk -v ip="$addr" '
                $1=="inet" {split($2,a,"/"); if(a[1]==ip) found=1} END {exit !found}' || return 2
            # A DHCP /1 may also have target 0.0.0.0. Require a default
            # prefix and parse each source independently (no cached gateway).
            local expr
            for expr in '@.route[@.mask=0].nexthop' '@.inactive.route[@.mask=0].nexthop' '@.data.router'; do
                sta_gw="$(printf '%s' "$sta" | jsonfilter -e "$expr" 2>/dev/null |
                    awk -F. 'NF==4 && $1>0 && $1<224 && $1!=127 {for(i=1;i<=4;i++) if($i!~/^[0-9]+$/ || $i>255) next; print;exit}')"
                [ -z "$sta_gw" ] || break
            done
            [ -n "$sta_gw" ] || return 2
            ;;
        *"Not connected"*) ;;
        *) [ -z "$sta_ssid" ] || return 2 ;;
    esac
    [ -n "$dm_wan_dev$sta_gw" ] || return 2
    route_lock_acquire || return 1
    repair_dual_v4 || rc=1
    route_lock_release
    return "$rc"
}

# An unreadable ruleset cannot establish that the old exclusive guard is gone.
dual_guard_state() {
    local tables rules
    tables="$(nft list tables 2>/dev/null)" || return 1
    if ! printf '%s\n' "$tables" | grep -qxF 'table inet f50pro_uplink_guard'; then
        echo absent
        return 0
    fi
    rules="$(nft list table inet f50pro_uplink_guard 2>/dev/null)" || return 1
    case "$rules" in
        *'iifname "phy0-sta0"'*|*'iifname "sipa_eth*"'*) echo exclusive ;;
        *'icmpv6 type no-route'*|*'icmpv6 no-route'*) echo standby ;;
        *) return 1 ;;
    esac
}

# A reload may have reached netifd even if the caller saw a timeout. Keep
# the original key lock throughout, but release the route lock before reload.
rollback_dual_commit() {
    local saved
    _restore_network_uplinks "$sta_net"
    uci commit network || log_msg "dual-mode: cannot persist rollback"
    if [ -n "$dm_gen" ]; then
        if [ "$old_gen" = __ABSENT__ ]; then
            rm -f "$UPLINK_GEN_FILE" || log_msg "dual-mode: failed to remove generation"
        else
            saved="$UPLINK_GEN_FILE.tmp.$$"
            printf '%s\n' "$old_gen" > "$saved" && mv -f "$saved" "$UPLINK_GEN_FILE" ||
                log_msg "dual-mode: cannot restore generation"
        fi
    fi
    if [ "$marker_removed" = 1 ] && [ -n "$old_marker" ]; then
        saved="$MODE_FILE.tmp.$$"
        printf '%s\n' "$old_marker" > "$saved" && mv -f "$saved" "$MODE_FILE" ||
            log_msg "dual-mode: cannot restore exclusive mode"
    fi
    if [ "$guard_touched" = 1 ] && [ -n "$old_guard_mode" ]; then
        apply_uplink_guard "$old_guard_mode" || log_msg "dual-mode: cannot restore guard"
    fi
    route_lock_release
    ubus -t 4 call network reload >/dev/null 2>&1 9>&- || log_msg "dual-mode: rollback reload failed"
}

apply_dual_uplink_mode() {
    local want_mode="$1" sta_net="" wan_m=10 wwan_m=40 sta_ssid="" sta_dis="0"
    local dm_wan_st="" dm_wan_up="false" dm_gen="" tries=0 rc=0
    local old_marker="" old_gen=__ABSENT__ marker_removed=0 guard_touched=0 old_guard_mode=clear guard=""
    local s_wan_dis s_wan_auto s_wan_def s_wan_met
    local s_wwan_dis s_wwan_auto s_wwan_def s_wwan_peer s_wwan_met
    if [ -e "$RUN/mu300/f50pro-switch-incomplete" ] && [ ! -d "$RUN/unisoc-data-sim-switch" ]; then
        log_msg "dual-mode[$want_mode]: detected stale f50pro-switch-incomplete without active switch; running radio-on reconciliation"
        "$BIN/mobile-data" radio-on >/dev/null 2>&1 9>&- || true
    fi
    sta_net="$(ucode -e '
import * as uci from "uci";
let c = uci.cursor();
let net = "";
c.foreach("wireless", "wifi-iface", (s) => {
    if (s.device == "radio0" && s.mode == "sta" && (!net || s[".name"] == "wwan_sta" || s.disabled != "1"))
        net = s.network || "wwan";
});
print(net || "wwan");
' 2>/dev/null || echo wwan)"
    [ -n "$sta_net" ] || sta_net="wwan"
    if [ "$want_mode" = "wifi_first" ]; then
        wan_m=50
        wwan_m=10
    fi
    # Do not expose the old exclusive link until every UCI write succeeded.
    # Restore just our options on failure; leave unrelated pending edits alone.
    _snapshot_network_uplinks "$sta_net"
    [ ! -f "$MODE_FILE" ] || old_marker="$(cat "$MODE_FILE")" || return 1
    [ ! -f "$UPLINK_GEN_FILE" ] || old_gen="$(cat "$UPLINK_GEN_FILE")" || return 1
    route_lock_acquire || return 1
    if ! {
        uci set network.wan.disabled='0' &&
        uci set network.wan.auto='1' &&
        uci set network.wan.defaultroute='1' &&
        uci set network.wan.metric="$wan_m" &&
        uci set "network.${sta_net}.disabled=0" &&
        uci set "network.${sta_net}.auto=1" &&
        uci set "network.${sta_net}.defaultroute=1" &&
        uci set "network.${sta_net}.peerdns=1" &&
        uci set "network.${sta_net}.metric=$wwan_m" &&
        uci commit network
    }; then
        _restore_network_uplinks "$sta_net"
        route_lock_release
        return 1
    fi
    # Retain the old exclusive marker, guard and generation until reload
    # succeeds. The key lock serializes other switches; never wait for netifd
    # while holding the hotplug lock.
    route_lock_release
    if ! ubus -t 4 call network reload >/dev/null 2>&1 9>&- || ! route_lock_acquire; then
        rollback_dual_commit
        return 1
    fi
    if ! guard="$(dual_guard_state)" || ! dm_gen="$(bump_uplink_gen)" || ! rm -f "$MODE_FILE"; then
        rollback_dual_commit
        return 1
    fi
    marker_removed=1
    case "$guard" in
        exclusive) old_guard_mode="$old_marker" ;;
        standby) old_guard_mode=wifi_first_v6_standby ;;
    esac
    if [ "$guard" != absent ]; then
        guard_touched=1
        if ! nft delete table inet f50pro_uplink_guard >/dev/null 2>&1 ||
           [ "$(dual_guard_state)" != absent ]; then
            rollback_dual_commit
            return 1
        fi
    fi
    set_sipa_ra_defrtr 1
    route_lock_release
    iw dev phy0-sta0 set power_save off >/dev/null 2>&1 || true
    sta_ssid="$(uci -q get wireless.wwan_sta.ssid || true)"
    sta_dis="$(uci -q get wireless.wwan_sta.disabled || echo 0)"
    if [ -n "$sta_ssid" ] && [ "$sta_dis" = "1" ]; then
        F50PRO_ASYNC_WIFI_RELOAD=1 apply_repeater_wifi_profile
    fi
    dm_wan_st="$(ubus -t 3 call network.interface.wan status 2>/dev/null || true)"
    dm_wan_up="$(printf '%s' "$dm_wan_st" | jsonfilter -e '@.up' 2>/dev/null || true)"
    if [ "$dm_wan_up" = "true" ]; then
        ubus -t 2 call network.interface.wan renew >/dev/null 2>&1 9>&- || true
    else
        ensure_cellular_wan_up "dual-mode[$want_mode]" 1
    fi
    DUAL_DEVICE=""
    DUAL_FALLBACK=false
    while :; do
        rc=0
        settle_dual_v4 || rc=$?
        [ "$rc" != 0 ] || break
        if [ "$rc" != 2 ] || [ "$tries" -ge 4 ] ||
           [ "$(get_current_data_mode)" != "$want_mode" ]; then
            reconcile_dual_uplink_ipv6 "" ""
            log_msg "dual-mode[$want_mode]: applied configuration but failed route verification"
            return 1
        fi
        if [ "$tries" = 0 ] && iw dev phy0-sta0 link 2>/dev/null | grep -q 'Connected to '; then
            ubus -t 2 call "network.interface.$sta_net" renew >/dev/null 2>&1 9>&- || true
        fi
        tries=$((tries+1))
        sleep 1
    done
    case "$want_mode:$DUAL_DEVICE" in
        wifi_first:phy0-sta0|cell_first:sipa_eth*) ;;
        *) DUAL_FALLBACK=true; log_msg "dual-mode[$want_mode]: preferred route unavailable, using $DUAL_DEVICE" ;;
    esac
    local dns_iface=wan
    [ "$DUAL_DEVICE" != phy0-sta0 ] || dns_iface="$sta_net"
    if ! grep -qxF "# Interface $dns_iface" /tmp/resolv.conf.d/resolv.conf.auto 2>/dev/null; then
        sync_active_resolv "$dns_iface"
    fi
    reconcile_dual_uplink_ipv6 "" ""
    # A leftover exclusive firewall guard or late mode change invalidates
    # the result even if the kernel reported the right IPv4 route earlier.
    [ "$(get_current_data_mode)" = "$want_mode" ] &&
        [ "$(cat "$UPLINK_GEN_FILE" 2>/dev/null)" = "$dm_gen" ] || return 1
    guard="$(dual_guard_state)" || return 1
    if [ "$want_mode:$DUAL_DEVICE" = "wifi_first:phy0-sta0" ]; then
        [ "$guard" = standby ] || return 1
    else
        [ "$guard" = absent ] || return 1
    fi
    if [ "${F50PRO_NO_ASYNC_RS:-0}" != "1" ]; then
        ( sleep 2; "${F50PRO_KEY_DISPATCH:-/usr/libexec/f50pro-key-dispatch.sh}" reconcile-dual-ipv6 retry reload >/dev/null 2>&1 ) </dev/null >/dev/null 2>&1 9>&- 5>&- &
    fi
    led_notify_refresh
}

cmd="${1:-status}"
case "$cmd" in
    status)
        cmd_status
        exit 0
        ;;
    gesture)
        g="${2:-}"
        if [ "$g" = "long" ]; then
            exec "$BIN/f50pro-key-action" long
        fi
        if [ "$g" = "short_invalid" ]; then
            log_msg "gesture[short_invalid]: >=5 clicks ignored"
            led_flash "wifi_red net_red" 4 90 90
            exit 0
        fi
        act="$(resolve_gesture_action "$g")"
        log_msg "gesture[$g] -> $act"
        if [ "$act" = "system_switch" ] || [ "$act" = "reboot" ]; then
            log_msg "gesture[$g]: emergency preempt bypass lock for $act"
            run_single_action "$act" 0 0
            exit 0
        fi
        if ! acquire_lock_wait 12; then
            log_msg "gesture[$g]: ignored (busy)"
            exit 0
        fi
        trap 'release_lock' EXIT
        trap 'release_lock; exit 143' INT TERM
        run_gesture_with_led "$g" "$act"
        ;;
    exec)
        act="${2:-none}"
        if [ "$act" = "system_switch" ] || [ "$act" = "reboot" ]; then
            log_msg "exec[$act]: emergency preempt bypass lock"
            run_single_action "$act" 0 0
            exit 0
        fi
        if ! acquire_lock; then
            log_msg "exec[$act]: ignored (busy)"
            exit 0
        fi
        trap 'release_lock' EXIT
        trap 'release_lock; exit 143' INT TERM
        log_msg "exec[$act]: triggered via LuCI/CLI"
        run_single_action "$act" 0 0
        led_notify_refresh
        ;;
    route-mode)
        want_mode="${2:-}"
        case "$want_mode" in
            wifi_only|cell_only|cell_first|wifi_first) ;;
            *)
                printf '{"ok":0,"code":"invalid_mode","error":"不支持的出口模式"}\n'
                exit 1
                ;;
        esac
        if ! acquire_lock_wait 4; then
            log_msg "route-mode[$want_mode]: ignored (busy)"
            printf '{"ok":0,"code":"busy","error":"当前有其它模式切换或切卡任务正在执行，请稍后再试"}\n'
            exit 1
        fi
        trap 'release_lock' EXIT
        trap 'release_lock; exit 143' INT TERM
        log_msg "route-mode[$want_mode]: triggered via LuCI/RPCD"
        if [ "$want_mode" = "cell_first" ] || [ "$want_mode" = "wifi_first" ]; then
            if apply_dual_uplink_mode "$want_mode"; then
                printf '{"ok":1,"mode":"%s","route_device":"%s","fallback":%s}\n' "$want_mode" "$DUAL_DEVICE" "$DUAL_FALLBACK"
                exit 0
            else
                printf '{"ok":0,"code":"apply_failed","error":"切换双网热备出口模式失败"}\n'
                exit 1
            fi
        fi
        LAST_MODE_ERR_CODE=""
        LAST_MODE_ERR_MSG=""
        WIFI_RELOAD_PENDING=0
        if F50PRO_STRICT_MODE_RC=1 F50PRO_ASYNC_WIFI_RELOAD=1 act_data_mode_set "$want_mode" 1; then
            led_notify_refresh
            if [ "$WIFI_RELOAD_PENDING" = "1" ]; then
                printf '{"ok":1,"mode":"%s","pending":true,"wifi_reloading":true}\n' "$want_mode"
            else
                printf '{"ok":1,"mode":"%s","pending":false,"wifi_reloading":false}\n' "$want_mode"
            fi
            exit 0
        else
            ucode -e 'print(sprintf("%J\n", { ok: 0, code: ARGV[0] || "refused", error: ARGV[1] || "切换出口模式失败" }));' \
                "${LAST_MODE_ERR_CODE:-refused}" "${LAST_MODE_ERR_MSG:-切换出口模式失败}"
            exit 1
        fi
        ;;
    sync-resolv)
        req_if="${2:-}"
        cur_m="$(get_current_data_mode)"
        case "$req_if:$cur_m" in
            wwan:wifi_only|wan:cell_only)
                sync_active_resolv "$req_if"
                ;;
        esac
        exit 0
        ;;
    long)
        exec "$BIN/f50pro-key-action" long
        ;;
    short1|short2|short3|short4)
        act="$(resolve_gesture_action "$cmd")"
        log_msg "gesture[$cmd] -> $act"
        if [ "$act" = "system_switch" ] || [ "$act" = "reboot" ]; then
            log_msg "gesture[$cmd]: emergency preempt bypass lock for $act"
            run_single_action "$act" 0 0
            exit 0
        fi
        if ! acquire_lock_wait 12; then
            log_msg "gesture[$cmd]: ignored (busy)"
            exit 0
        fi
        trap 'release_lock' EXIT
        trap 'release_lock; exit 143' INT TERM
        run_gesture_with_led "$cmd" "$act"
        ;;
    short_invalid)
        log_msg "gesture[short_invalid]: >=5 clicks ignored"
        led_flash "wifi_red net_red" 4 90 90
        ;;
    standby-guard)
        cmd_standby_guard
        ;;
    refresh-qos)
        if ! acquire_lock; then
            exit 0
        fi
        trap 'release_lock' EXIT
        trap 'release_lock; exit 143' INT TERM
        cmd_refresh_qos
        ;;
    uplink-guard)
        apply_uplink_guard "${2:-clear}"
        exit 0
        ;;
    reconcile-dual-ipv6)
        reconcile_dual_uplink_ipv6 "${2:-}" "${3:-}"
        exit 0
        ;;
    sleep-old-link)
        if ! acquire_lock_wait 5; then
            exit 0
        fi
        trap 'release_lock' EXIT
        trap 'release_lock; exit 143' INT TERM
        cmd_sleep_old_link "${2:-}" "${3:-}"
        ;;
    probe-sims|boot-check)
        if ! acquire_lock; then
            log_msg "$cmd: ignored (busy)"
            exit 0
        fi
        trap 'release_lock' EXIT
        trap 'release_lock; exit 143' INT TERM
        if [ "$cmd" = "probe-sims" ]; then cmd_probe_sims "${2:-}"; else cmd_boot_check; fi
        ;;
    *)
        echo "Usage: $0 {gesture <g>|exec <action>|short1..4|long|probe-sims|boot-check|standby-guard|refresh-qos|status}" >&2
        exit 2
        ;;
esac

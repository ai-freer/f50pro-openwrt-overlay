#!/bin/sh
# Idempotently re-apply local overrides and gate redundant addon sync on cold boot.
set -eu
RC_BOOT=0
[ "${1:-}" = "--rc-boot" ] && RC_BOOT=1
SRC=/etc/f50pro-local/files
STAMP_FILE=/etc/f50pro-local/.addon-sync.stamp
NEED_RPCD=0
NEED_TRAFFIC=0
NEED_LEDS=0

compute_addon_stamp() {
    {
        [ -f /etc/f50pro-rootfs-id ] && cat /etc/f50pro-rootfs-id || echo no-rootfs-id
        [ -f /mnt/mu300-disk/addons/state/enabled.list ] && cat /mnt/mu300-disk/addons/state/enabled.list || echo no-enabled-list
        for mf in /mnt/mu300-disk/addons/packs/*/manifest.json; do
            [ -f "$mf" ] || continue
            sha256sum "$mf" 2>/dev/null || true
        done
    } | sha256sum | cut -d' ' -f1
}

CUR_STAMP="$(compute_addon_stamp)"
if [ "$RC_BOOT" = 1 ]; then
    if [ -x /mnt/mu300-disk/addons/bin/f50pro-addon ]; then
        RUID="$(tr -d ' \r\n' < /etc/f50pro-rootfs-id 2>/dev/null || true)"
        SAVED_STAMP="$(cat "$STAMP_FILE" 2>/dev/null || true)"
        NEED_SYNC=0
        if [ ! -x /opt/mu300/bin/mobile-data ] || [ -z "$CUR_STAMP" ] || [ "$CUR_STAMP" != "$SAVED_STAMP" ]; then
            NEED_SYNC=1
        elif [ -n "$RUID" ] && [ -d "/mnt/mu300-disk/addons/state/rootfs/$RUID/intents" ]; then
            for intf in "/mnt/mu300-disk/addons/state/rootfs/$RUID/intents"/*; do
                [ -f "$intf" ] && NEED_SYNC=1 && break
            done
        fi
        if [ "$NEED_SYNC" = 1 ]; then
            /mnt/mu300-disk/addons/bin/f50pro-addon sync --boot >/tmp/f50pro-addon-boot.log 2>&1 || true
        else
            printf 'f50pro-local: skipping redundant f50pro-addon sync --boot (stamp matched)\n' >/tmp/f50pro-addon-boot.log
        fi
    fi
    if [ -x /etc/f50pro-key-action-a1 ]; then
        if [ ! -f /opt/mu300/bin/f50pro-key-action ] || ! cmp -s /etc/f50pro-key-action-a1 /opt/mu300/bin/f50pro-key-action; then
            cp -pf /etc/f50pro-key-action-a1 /opt/mu300/bin/f50pro-key-action
        fi
    fi
fi

for rel in \
    usr/share/ucode/mu300/dash.uc \
    usr/libexec/unisoc-modem/cpu-thermal.uc \
    usr/libexec/unisoc-modem/traffic-core.uc \
    www/luci-static/resources/mu300/sim-core.js \
    www/luci-static/resources/view/mu300/locks.js \
    opt/mu300/bin/f50pro-card-profile \
    opt/mu300/bin/mu300-physical-sim \
    opt/mu300/bin/mu300-data-sim \
    opt/mu300/bin/mu300-sms \
    opt/mu300/bin/f50pro-cell-guard \
    opt/mu300/bin/f50pro-oc-bypass-sync \
    opt/mu300/bin/f50pro-netcheck \
    opt/mu300/bin/f50pro-homecheck \
    opt/mu300/bin/f50pro-camera \
    opt/mu300/bin/f50pro-plan-rollover \
    opt/mu300/bin/f50pro-security-sync \
    opt/mu300/bin/f50pro-wifi-profiles \
    etc/init.d/f50pro-cell-guard \
    etc/hotplug.d/iface/97-f50pro-data-mode \
    usr/libexec/f50pro-key-dispatch.sh \
    usr/libexec/unisoc-modem/roaming \
    usr/libexec/rpcd/mu300dash \
    usr/libexec/rpcd/f50app \
    www/luci-static/resources/view/mu300/simple.js \
    usr/sbin/u30pro-usb \
    usr/sbin/f50pro-leds \
    lib/upgrade/keep.d/f50pro-local; do
    [ -f "$SRC/$rel" ] || continue
    case "$rel" in
        opt/mu300/bin/*|etc/init.d/*|etc/hotplug.d/iface/*|usr/libexec/rpcd/*|usr/sbin/*|usr/libexec/f50pro-key-dispatch.sh|usr/libexec/unisoc-modem/roaming)
            want_mode=755 ;;
        *)
            want_mode=644 ;;
    esac
    chmod "$want_mode" "$SRC/$rel" 2>/dev/null || true
    cur_mode=$(stat -c '%a' "/$rel" 2>/dev/null || echo "")
    if [ ! -f "/$rel" ] || ! cmp -s "$SRC/$rel" "/$rel" || [ "$cur_mode" != "$want_mode" ]; then
        mkdir -p "$(dirname "/$rel")"
        cp -pf "$SRC/$rel" "/$rel.tmp.$$"
        chown 0:0 "/$rel.tmp.$$" 2>/dev/null || true
        chmod "$want_mode" "/$rel.tmp.$$"
        mv -f "/$rel.tmp.$$" "/$rel"
        case "$rel" in
            usr/share/ucode/mu300/dash.uc|usr/libexec/unisoc-modem/cpu-thermal.uc|usr/libexec/rpcd/*)
                NEED_RPCD=1 ;;
            usr/libexec/unisoc-modem/traffic-core.uc)
                NEED_TRAFFIC=1 ;;
            usr/sbin/f50pro-leds)
                NEED_LEDS=1 ;;
        esac
        logger -t f50pro-local "applied override /$rel (mode $want_mode)" || true
    fi
done

if [ -x /etc/init.d/f50pro-cell-guard ]; then
    /etc/init.d/f50pro-cell-guard enable >/dev/null 2>&1 || true
    pgrep -f '/opt/mu300/bin/f50pro-cell-guard' >/dev/null 2>&1 || /etc/init.d/f50pro-cell-guard start >/dev/null 2>&1 || true
fi

if [ -x /opt/mu300/bin/f50pro-plan-rollover ]; then
    if ! grep -q 'f50pro-plan-rollover' /etc/crontabs/root 2>/dev/null; then
        printf '1,15,30,45 * * * * /opt/mu300/bin/f50pro-plan-rollover >/dev/null 2>&1\n' >> /etc/crontabs/root
        /etc/init.d/cron reload >/dev/null 2>&1 || true
    fi
    /opt/mu300/bin/f50pro-plan-rollover >/dev/null 2>&1 || true
fi

if [ -x /etc/f50pro-local/apply-companion.sh ]; then
    /etc/f50pro-local/apply-companion.sh || true
fi

if [ "$NEED_RPCD" = 1 ]; then
    /etc/init.d/rpcd restart >/dev/null 2>&1 || true
fi
if [ "$NEED_TRAFFIC" = 1 ]; then
    /etc/init.d/unisoc-traffic restart >/dev/null 2>&1 || true
fi
if [ "$NEED_LEDS" = 1 ]; then
    /etc/init.d/f50pro-leds restart >/dev/null 2>&1 || true
fi
if [ -x /opt/mu300/bin/f50pro-security-sync ]; then
    /opt/mu300/bin/f50pro-security-sync --all >/dev/null 2>&1 || true
fi
if [ -f /etc/rc.local ]; then
    if ! grep -q '/etc/f50pro-local/apply.sh --rc-boot' /etc/rc.local 2>/dev/null || ! sh -n /etc/rc.local 2>/dev/null; then
        awk '
            /^if \[ -x \/mnt\/mu300-disk\/addons\/bin\/f50pro-addon \]; then[[:space:]]*$/ { skip_block=1; next }
            /^if \[ -x \/etc\/f50pro-local\/apply\.sh \]; then[[:space:]]*$/ { skip_block=1; next }
            skip_block && /^[[:space:]]*fi[[:space:]]*$/ { skip_block=0; next }
            skip_block && (/^[[:space:]]*$/ || /^#/) { skip_block=0 }
            skip_block { next }
            /^# F50 Pro (Hot-Plug Addon Auto-Resync|Step-1 Local Overrides|Boot Sync)/ { next }
            /^exit 0[[:space:]]*$/ && !inserted {
                print ""
                print "# F50 Pro Boot Sync (fast-path skips redundant addon redeploy when stamp matches)"
                print "if [ -x /etc/f50pro-local/apply.sh ]; then"
                print "    /etc/f50pro-local/apply.sh --rc-boot >/tmp/f50pro-local-boot.log 2>&1 || true"
                print "elif [ -x /mnt/mu300-disk/addons/bin/f50pro-addon ]; then"
                print "    /mnt/mu300-disk/addons/bin/f50pro-addon sync --boot >/tmp/f50pro-addon-boot.log 2>&1 || true"
                print "fi"
                print ""
                inserted=1
            }
            { print }
        ' /etc/rc.local > /etc/rc.local.tmp.$$
        if sh -n /etc/rc.local.tmp.$$ 2>/dev/null; then
            chmod 755 /etc/rc.local.tmp.$$ && mv -f /etc/rc.local.tmp.$$ /etc/rc.local
            logger -t f50pro-local "updated /etc/rc.local to use apply.sh --rc-boot fast path" || true
        else
            rm -f /etc/rc.local.tmp.$$
            logger -t f50pro-local "WARN: refused to install invalid /etc/rc.local rewrite" || true
        fi
    fi
fi

REPEATER_SCRIPT="${F50PRO_REPEATER_SCRIPT:-/usr/libexec/f50pro-wifi-repeater.sh}"
if [ -f "$REPEATER_SCRIPT" ] && grep -q '^[[:space:]]*ap_missing_secs=0[[:space:]]*$' "$REPEATER_SCRIPT" 2>/dev/null; then
    awk '
        /^[[:space:]]*ap_missing_secs=0[[:space:]]*$/ {
            hold = $0
            if ((getline nxt) > 0) {
                if (nxt ~ /^[[:space:]]*sta_ssid="\$\(uci -q get "wireless\.\$sta_sec\.ssid"\)"/) {
                    sub(/ap_missing_secs=0/, "[ \"$(cat /etc/f50pro-data-mode 2>/dev/null || true)\" = \"cell_only\" ] || ap_missing_secs=0", hold)
                }
                print hold
                print nxt
                next
            }
            print hold
            next
        }
        { print }
    ' "$REPEATER_SCRIPT" > "${REPEATER_SCRIPT}.tmp.$$"
    if ! cmp -s "$REPEATER_SCRIPT" "${REPEATER_SCRIPT}.tmp.$$" && sh -n "${REPEATER_SCRIPT}.tmp.$$" 2>/dev/null; then
        chmod 755 "${REPEATER_SCRIPT}.tmp.$$" && mv -f "${REPEATER_SCRIPT}.tmp.$$" "$REPEATER_SCRIPT"
        logger -t f50pro-local "patched ap_missing_secs reset loop in $REPEATER_SCRIPT" || true
        if [ "$REPEATER_SCRIPT" = "/usr/libexec/f50pro-wifi-repeater.sh" ] && [ -x /etc/init.d/f50pro-repeater ]; then
            /etc/init.d/f50pro-repeater restart >/dev/null 2>&1 || true
        fi
    else
        rm -f "${REPEATER_SCRIPT}.tmp.$$"
    fi
fi

if [ -f /mnt/mu300-disk/addons/state/enabled.list ] && [ -n "$CUR_STAMP" ]; then
    printf '%s\n' "$CUR_STAMP" > "${STAMP_FILE}.tmp.$$" && mv -f "${STAMP_FILE}.tmp.$$" "$STAMP_FILE"
fi

if { [ -e /etc/unisoc-modem/cards/switch-journal.json ] || [ -e /run/f50pro-card-profile.stopped ]; } &&
   [ ! -d /run/unisoc-data-sim-switch ] && [ -x /opt/mu300/bin/f50pro-card-profile ]; then
    /opt/mu300/bin/f50pro-card-profile reconcile >/dev/null 2>&1 || true
    logger -t f50pro-local "reconciled pending card-profile transaction on apply" || true
fi

if [ "$(cat /etc/mu300/default-boot 2>/dev/null)" = "linux" ] && [ -x /opt/mu300/bin/mu300-next-boot ]; then
    /opt/mu300/bin/mu300-next-boot --rearm >/dev/null 2>&1 || true
fi

if [ -x /usr/libexec/f50pro-key-dispatch.sh ]; then
    /usr/libexec/f50pro-key-dispatch.sh reconcile-dual-ipv6 >/dev/null 2>&1 || true
    /usr/libexec/f50pro-key-dispatch.sh reconcile-wifi-profile >/dev/null 2>&1 || true
fi
if [ -x /etc/init.d/tailscale ] && pidof tailscaled >/dev/null 2>&1; then
    ts_state="$(tailscale status --json 2>/dev/null | jsonfilter -e '@.BackendState' 2>/dev/null || true)"
    if [ "$ts_state" = "Running" ] && { [ -z "$(ip -4 addr show dev tailscale0 2>/dev/null)" ] || [ -z "$(ip -4 route show table 52 2>/dev/null)" ]; }; then
        /etc/init.d/tailscale restart >/dev/null 2>&1 || true
        logger -t f50pro-local "restarted tailscale to restore tailscale0 addr/table-52" || true
    fi
fi
exit 0

#!/bin/sh
# Idempotently re-apply local overrides and gate redundant addon sync on cold boot.
set -eu
RC_BOOT=0
[ "${1:-}" = "--rc-boot" ] && RC_BOOT=1
SRC=/etc/f50pro-local/files
STAMP_FILE=/etc/f50pro-local/.addon-sync.stamp
PENDING=/run/f50pro-local
mkdir -p "$PENDING"
regular_target() {
    [ ! -L "$1" ] && { [ ! -e "$1" ] || [ -f "$1" ]; }
}

FAILED=0
SYNC_OK=0
CUR_STAMP=""
stage=""
trap 'if [ -n "$stage" ]; then rm -f "$stage"; fi' EXIT
fail_step() {
    FAILED=1
    logger -t f50pro-local "ERROR: $1" || true
    echo "f50pro-local: $1" >&2
}

# Only a verified --rc-boot sync can issue a v2 receipt. Older receipts
# might have been produced by a hot apply or by a failed addon command.
compute_addon_stamp() {
    set -- /etc/f50pro-rootfs-id /mnt/mu300-disk/addons/state/enabled.list
    for mf in /mnt/mu300-disk/addons/packs/*/manifest.json; do
        [ -f "$mf" ] || continue
        set -- "$@" "$mf"
    done
    hashes=$(sha256sum "$@") || return 1
    digest=$(printf '%s\n' "$hashes" | sha256sum) || return 1
    digest="${digest%% *}"
    [ "${#digest}" -eq 64 ] || return 1
    printf 'v2:%s\n' "$digest"
}

mobile_ready() {
    [ -f /opt/mu300/bin/mobile-data ] && [ -x /opt/mu300/bin/mobile-data ]
}

if [ "$RC_BOOT" = 1 ]; then
    regular_target "$STAMP_FILE" || exit 1
    if [ -x /mnt/mu300-disk/addons/bin/f50pro-addon ]; then
        CUR_STAMP="$(compute_addon_stamp)" || CUR_STAMP=""
        RUID="$(tr -d ' \r\n' < /etc/f50pro-rootfs-id 2>/dev/null || true)"
        SAVED_STAMP="$(cat "$STAMP_FILE" 2>/dev/null || true)"
        NEED_SYNC=0
        if [ -z "$RUID" ] || ! mobile_ready || [ -z "$CUR_STAMP" ] || [ "$CUR_STAMP" != "$SAVED_STAMP" ]; then
            NEED_SYNC=1
        elif [ -n "$RUID" ] && [ -d "/mnt/mu300-disk/addons/state/rootfs/$RUID/intents" ]; then
            for intf in "/mnt/mu300-disk/addons/state/rootfs/$RUID/intents"/*; do
                [ -f "$intf" ] && NEED_SYNC=1 && break
            done
        fi
        if [ "$NEED_SYNC" = 1 ]; then
            # Invalidate even a matching stamp (missing executable or pending intent).
            rm -f "$STAMP_FILE"
            if /mnt/mu300-disk/addons/bin/f50pro-addon sync --boot >/tmp/f50pro-addon-boot.log 2>&1 &&
               mobile_ready; then
                SYNC_OK=1
            else
                fail_step "addon sync incomplete, retry next boot"
            fi
        else
            printf 'f50pro-local: skipping redundant f50pro-addon sync --boot (stamp matched)\n' >/tmp/f50pro-addon-boot.log
        fi
    elif [ -f "$STAMP_FILE" ] || [ -f /mnt/mu300-disk/addons/state/enabled.list ]; then
        rm -f "$STAMP_FILE"
        fail_step "addon manager missing"
    fi
    key=/opt/mu300/bin/f50pro-key-action
    regular_target /etc/f50pro-key-action-a1 || exit 1
    if [ -f /etc/f50pro-key-action-a1 ]; then
        regular_target "$key" || exit 1
        chmod 755 /etc/f50pro-key-action-a1
        attrs=""
        if [ -f "$key" ]; then attrs=$(stat -c '%a:%u:%g' "$key"); fi
        if [ "$attrs" != "755:0:0" ] || ! cmp -s /etc/f50pro-key-action-a1 "$key"; then
            mkdir -p "$(dirname "$key")"
            stage="$key.tmp.$$"
            cp -f /etc/f50pro-key-action-a1 "$stage"
            chown 0:0 "$stage"
            chmod 755 "$stage"
            mv -f "$stage" "$key"
            stage=""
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
    opt/mu300/bin/f50pro-cell-sample \
    opt/mu300/bin/f50pro-cell-guard \
    opt/mu300/bin/f50pro-oc-bypass-sync \
    opt/mu300/bin/f50pro-netcheck \
    opt/mu300/bin/f50pro-homecheck \
    opt/mu300/bin/f50pro-camera \
    opt/mu300/bin/f50pro-plan-rollover \
    opt/mu300/bin/f50pro-security-sync \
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
    if [ ! -f "$SRC/$rel" ] || [ -L "$SRC/$rel" ] || ! regular_target "/$rel"; then
        echo "f50pro-local: invalid source or destination for $rel" >&2
        exit 1
    fi
    case "$rel" in
        opt/mu300/bin/*|etc/init.d/*|etc/hotplug.d/iface/*|usr/libexec/rpcd/*|usr/sbin/*|usr/libexec/f50pro-key-dispatch.sh|usr/libexec/unisoc-modem/roaming)
            want_mode=755 ;;
        *)
            want_mode=644 ;;
    esac
    chmod "$want_mode" "$SRC/$rel"
    attrs=""
    if [ -f "/$rel" ]; then attrs=$(stat -c '%a:%u:%g' "/$rel"); fi
    if [ "$attrs" != "$want_mode:0:0" ] || ! cmp -s "$SRC/$rel" "/$rel"; then
        mkdir -p "$(dirname "/$rel")"
        stage="/$rel.tmp.$$"
        cp -f "$SRC/$rel" "$stage"
        chown 0:0 "$stage"
        chmod "$want_mode" "$stage"
        # Record the service action before rename so an interrupted apply can retry.
        case "$rel" in
            usr/share/ucode/mu300/dash.uc|usr/libexec/unisoc-modem/cpu-thermal.uc|usr/libexec/rpcd/*)
                : > "$PENDING/rpcd" ;;
            usr/libexec/unisoc-modem/traffic-core.uc)
                : > "$PENDING/unisoc-traffic" ;;
            usr/sbin/f50pro-leds)
                : > "$PENDING/f50pro-leds" ;;
        esac
        mv -f "$stage" "/$rel"
        stage=""
        logger -t f50pro-local "applied override /$rel (mode $want_mode)" || true
    fi
done

if [ -x /etc/init.d/f50pro-cell-guard ]; then
    /etc/init.d/f50pro-cell-guard enable >/dev/null 2>&1 || fail_step "cell guard enable failed"
    pgrep -f '/opt/mu300/bin/f50pro-cell-guard' >/dev/null 2>&1 || /etc/init.d/f50pro-cell-guard start >/dev/null 2>&1 || fail_step "cell guard start failed"
fi

if [ -x /opt/mu300/bin/f50pro-plan-rollover ]; then
    if ! grep -q 'f50pro-plan-rollover' /etc/crontabs/root 2>/dev/null; then
        printf '1,15,30,45 * * * * /opt/mu300/bin/f50pro-plan-rollover >/dev/null 2>&1\n' >> /etc/crontabs/root
        /etc/init.d/cron reload >/dev/null 2>&1 || true
    fi
    /opt/mu300/bin/f50pro-plan-rollover >/dev/null 2>&1 || true
fi

if [ -f /etc/f50pro-local/apply-companion.sh ] && [ -x /etc/f50pro-local/apply-companion.sh ]; then
    /etc/f50pro-local/apply-companion.sh || fail_step "companion apply failed"
else
    fail_step "missing companion installer"
fi

for svc in rpcd unisoc-traffic f50pro-leds; do
    if [ -f "$PENDING/$svc" ]; then
        if "/etc/init.d/$svc" restart >/dev/null 2>&1; then
            rm -f "$PENDING/$svc"
        else
            fail_step "restart failed for $svc"
        fi
    fi
done
if [ -x /opt/mu300/bin/f50pro-security-sync ]; then
    /opt/mu300/bin/f50pro-security-sync --all >/dev/null 2>&1 || fail_step "security sync not verified"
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
        if sh -n /etc/rc.local.tmp.$$ 2>/dev/null && grep -qF "/etc/f50pro-local/apply.sh --rc-boot" /etc/rc.local.tmp.$$; then
            chmod 755 /etc/rc.local.tmp.$$
            mv -f /etc/rc.local.tmp.$$ /etc/rc.local
            logger -t f50pro-local "updated /etc/rc.local to use apply.sh --rc-boot fast path" || true
        else
            rm -f /etc/rc.local.tmp.$$
            fail_step "refused invalid /etc/rc.local rewrite"
        fi
    fi
fi

if { [ -e /etc/unisoc-modem/cards/switch-journal.json ] || [ -e /run/f50pro-card-profile.stopped ]; } &&
   [ ! -d /run/unisoc-data-sim-switch ] && [ -x /opt/mu300/bin/f50pro-card-profile ]; then
    if /opt/mu300/bin/f50pro-card-profile reconcile >/dev/null 2>&1; then
        logger -t f50pro-local "reconciled pending card-profile transaction on apply" || true
    else
        fail_step "card-profile reconciliation failed"
    fi
fi

if [ "$(cat /etc/mu300/default-boot 2>/dev/null)" = "linux" ] && [ -x /opt/mu300/bin/mu300-next-boot ]; then
    /opt/mu300/bin/mu300-next-boot --rearm >/dev/null 2>&1 || true
fi

if [ -x /usr/libexec/f50pro-key-dispatch.sh ]; then
    /usr/libexec/f50pro-key-dispatch.sh reconcile-dual-ipv6 >/dev/null 2>&1 || true
fi
if [ -x /etc/init.d/tailscale ] && pidof tailscaled >/dev/null 2>&1; then
    ts_state="$(tailscale status --json 2>/dev/null | jsonfilter -e '@.BackendState' 2>/dev/null || true)"
    if [ "$ts_state" = "Running" ] && { [ -z "$(ip -4 addr show dev tailscale0 2>/dev/null)" ] || [ -z "$(ip -4 route show table 52 2>/dev/null)" ]; }; then
        /etc/init.d/tailscale restart >/dev/null 2>&1 || true
        logger -t f50pro-local "restarted tailscale to restore tailscale0 addr/table-52" || true
    fi
fi
if [ "$SYNC_OK" = 1 ] && [ "$FAILED" = 0 ] && [ -n "$CUR_STAMP" ]; then
    if after=$(compute_addon_stamp) && [ "$after" = "$CUR_STAMP" ]; then
        stage="$STAMP_FILE.tmp.$$"
        printf '%s\n' "$CUR_STAMP" > "$stage"
        mv -f "$stage" "$STAMP_FILE"
        stage=""
    else
        fail_step "addon inputs changed during sync"
    fi
fi
exit "$FAILED"

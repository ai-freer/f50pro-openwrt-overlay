#!/bin/sh
# Idempotently re-apply local overrides after f50pro-addon sync --boot.
set -eu
SRC=/etc/f50pro-local/files
NEED_RPCD=0
NEED_TRAFFIC=0
NEED_LEDS=0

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
    etc/init.d/f50pro-cell-guard \
    etc/hotplug.d/iface/97-f50pro-data-mode \
    usr/libexec/f50pro-key-dispatch.sh \
    usr/libexec/unisoc-modem/roaming \
    usr/libexec/rpcd/mu300dash \
    usr/libexec/rpcd/f50app \
    www/luci-static/resources/view/mu300/simple.js \
    usr/sbin/u30pro-usb \
    usr/sbin/f50pro-leds; do
    [ -f "$SRC/$rel" ] || continue
    if [ ! -f "/$rel" ] || ! cmp -s "$SRC/$rel" "/$rel"; then
        mkdir -p "$(dirname "/$rel")"
        cp -pf "$SRC/$rel" "/$rel.tmp.$$"
        case "$rel" in
            opt/mu300/bin/f50pro-card-profile|opt/mu300/bin/f50pro-cell-guard|opt/mu300/bin/f50pro-oc-bypass-sync|opt/mu300/bin/f50pro-netcheck|opt/mu300/bin/f50pro-homecheck|opt/mu300/bin/f50pro-camera|opt/mu300/bin/f50pro-plan-rollover|opt/mu300/bin/f50pro-security-sync|opt/mu300/bin/mu300-sms|etc/init.d/f50pro-cell-guard|etc/hotplug.d/iface/97-f50pro-data-mode|usr/libexec/f50pro-key-dispatch.sh|usr/libexec/rpcd/f50app|usr/sbin/u30pro-usb|usr/sbin/f50pro-leds)
                chmod 755 "/$rel.tmp.$$" ;;
            *)
                chmod 644 "/$rel.tmp.$$" ;;
        esac
        mv -f "/$rel.tmp.$$" "/$rel"
        case "$rel" in
            usr/share/ucode/mu300/dash.uc|usr/libexec/unisoc-modem/cpu-thermal.uc|usr/libexec/rpcd/mu300dash|usr/libexec/rpcd/f50app)
                NEED_RPCD=1 ;;
            usr/libexec/unisoc-modem/traffic-core.uc)
                NEED_TRAFFIC=1 ;;
            usr/sbin/f50pro-leds)
                NEED_LEDS=1 ;;
        esac
        logger -t f50pro-local "applied override /$rel" || true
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
if [ -x /usr/libexec/f50pro-key-dispatch.sh ]; then
    /usr/libexec/f50pro-key-dispatch.sh reconcile-dual-ipv6 >/dev/null 2>&1 || true
fi
exit 0

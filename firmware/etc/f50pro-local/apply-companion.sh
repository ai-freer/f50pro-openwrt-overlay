#!/bin/sh
# F50 伴侣界面（简洁首页 / f50app 接口 / PWA / 高级模式补丁）的幂等重放。
# 由 /etc/f50pro-local/apply.sh 在开机或 addon 同步后调用；可单独重复执行。
set -eu
stage=""
trap 'if [ -n "$stage" ]; then rm -f "$stage"; fi' EXIT
SRC=/etc/f50pro-local/files
PENDING=/run/f50pro-local
mkdir -p "$PENDING"
regular_target() {
    [ ! -L "$1" ] && { [ ! -e "$1" ] || [ -f "$1" ]; }
}
NEED_MENU=0

for rel in \
    usr/libexec/rpcd/f50app \
    usr/share/rpcd/acl.d/f50app.json \
    usr/share/rpcd/acl.d/luci-app-f50pro-companion.json \
    usr/share/luci/menu.d/zz-f50-companion.json \
    www/luci-static/resources/view/mu300/simple.js \
    www/luci-static/f50app/manifest.json \
    www/luci-static/f50app/icon-180.png \
    www/luci-static/f50app/icon-192.png \
    www/luci-static/f50app/icon-512.png \
    www/luci-static/f50app/mode-toggle.js; do
    if [ ! -f "$SRC/$rel" ] || [ -L "$SRC/$rel" ] || ! regular_target "/$rel"; then
        echo "f50pro-local: invalid source or destination for $rel" >&2
        exit 1
    fi
    case "$rel" in
        usr/libexec/rpcd/f50app) want_mode=755 ;;
        *) want_mode=644 ;;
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
            usr/libexec/rpcd/f50app) : > "$PENDING/companion-reload" ;;
            usr/share/rpcd/acl.d/*) : > "$PENDING/companion-reload" ;;
            usr/share/luci/menu.d/*) NEED_MENU=1 ;;
        esac
        mv -f "$stage" "/$rel"
        stage=""
        logger -t f50pro-local "companion: applied /$rel (mode $want_mode)" || true
    fi
done

# 首次种子：设备档案（仅当文件不存在时写入，避免覆盖用户修改）
mkdir -p /etc/f50app
[ ! -L /etc/f50app ] && [ ! -L /etc/f50app/devices.json ] || exit 1
chmod 700 /etc/f50app
owner=$(stat -c '%u:%g' /etc/f50app)
if [ "$owner" != 0:0 ]; then chown 0:0 /etc/f50app; fi
if [ ! -e /etc/f50app/devices.json ]; then
    (umask 077; printf '{}\n' > /etc/f50app/devices.json)
    logger -t f50pro-local "companion: seeded /etc/f50app/devices.json" || true
fi
[ -f /etc/f50app/devices.json ] || exit 1
profile_attrs=$(stat -c '%a:%u:%g' /etc/f50app/devices.json)
if [ "$profile_attrs" != 600:0:0 ]; then
    chown 0:0 /etc/f50app/devices.json
    chmod 600 /etc/f50app/devices.json
fi

# 主题侧栏：
# 1) 「总览」下把 home 标为简洁概览，并加回详细的运行看板（admin/dashboard）
# 2) 「OpenClash」改名「回家与代理」，并入 Tailscale，清空原「远程与服务」
MENU_JS=/www/luci-static/resources/menu-f50v3.js
if [ -f "$MENU_JS" ] && ! grep -q "rel: 'dashboard'" "$MENU_JS" && grep -q "{ rel: 'home'," "$MENU_JS"; then
    sed -i "s#{ rel: 'home',\( *\)label: '运行看板', aliases: '[^']*' },#{ rel: 'home',\1label: '简洁概览', aliases: '首页 概览 简洁 simple home' },\n\t\t\t{ rel: 'dashboard',       label: '运行看板', aliases: 'dashboard 看板 详细 高级 sim 5g' },#" "$MENU_JS"
    grep -q "rel: 'dashboard'" "$MENU_JS" && NEED_MENU=1 && logger -t f50pro-local "companion: patched $MENU_JS (overview)" || true
fi
if [ -f "$MENU_JS" ] && ! grep -q "label: '回家与代理'" "$MENU_JS" && grep -q "id: 'openclash', domain: 'network', label: 'OpenClash'," "$MENU_JS"; then
    sed -i \
        -e "s#id: 'openclash', domain: 'network', label: 'OpenClash',#id: 'openclash', domain: 'network', label: '回家与代理',#" \
        -e "/{ relPrefix: 'services\/openclash', aliases: 'openclash clash 代理 节点' }/a\\\t\t\t,{ rel: 'services/tailscale', label: '回家（Tailscale）', aliases: 'tailscale vpn 组网 远程 回家' }" \
        -e "/{ rel: 'services\/tailscale', label: 'Tailscale', aliases: 'tailscale vpn 组网 远程' }/d" \
        "$MENU_JS"
    # Fix comma placement so OpenClash line has trailing comma and Tailscale line has none
    sed -i \
        -e "s#{ relPrefix: 'services/openclash', aliases: 'openclash clash 代理 节点' }#{ relPrefix: 'services/openclash', aliases: 'openclash clash 代理 节点' },#" \
        -e "s#,{ rel: 'services/tailscale', label: '回家（Tailscale）',#{ rel: 'services/tailscale', label: '回家（Tailscale）',#" \
        "$MENU_JS"
    grep -q "label: '回家与代理'" "$MENU_JS" && NEED_MENU=1 && logger -t f50pro-local "companion: patched $MENU_JS (回家与代理)" || true
fi

# 高级运行看板：设备上未安装 f50pro-vowifi 时不要把默认数据卡预设误锁为「待核验」
HOME_JS=/www/luci-static/resources/view/mu300/home.js
if [ -f "$HOME_JS" ] && ! grep -q "F50 companion vowifi-absent" "$HOME_JS" && grep -q "var callVowifiStatus = rpc.declare({ object: 'f50pro-vowifi'" "$HOME_JS"; then
    stage="$HOME_JS.tmp.$$"
    awk '
    /var callVowifiStatus = rpc\.declare\(\{ object: '\''f50pro-vowifi'\''/ {
        print "/* F50 companion vowifi-absent */"
        print "var callVowifiStatusRaw = rpc.declare({ object: '\''f50pro-vowifi'\'', method: '\''status'\'', nobatch: true });"
        print "var _f50VowifiPresent = null;"
        print "function callVowifiStatus() {"
        print "\tvar absent = { ok: 1, running: false, stale: false, config: {}, runtime: { slots: {} }, absent: true };"
        print "\tif (_f50VowifiPresent === false) return Promise.resolve(absent);"
        print "\tif (_f50VowifiPresent === true) return callVowifiStatusRaw();"
        print "\treturn rpc.list('\''f50pro-vowifi'\'').then(function(l) {"
        print "\t\tvar has = !!(l && l['\''f50pro-vowifi'\'']);"
        print "\t\tif (!has) { _f50VowifiPresent = false; return absent; }"
        print "\t\t_f50VowifiPresent = true;"
        print "\t\treturn callVowifiStatusRaw();"
        print "\t}, function() {"
        print "\t\treturn callVowifiStatusRaw().then(function(r) { _f50VowifiPresent = true; return r; }, function(err) {"
        print "\t\t\tvar msg = String((err && (err.message || err)) || '\'''\'');"
        print "\t\t\tif (/not found/i.test(msg)) { _f50VowifiPresent = false; return absent; }"
        print "\t\t\tthrow err;"
        print "\t\t});"
        print "\t});"
        print "}"
        next
    }
    { print }
    ' "$HOME_JS" > "$stage"
    chown 0:0 "$stage"
    chmod 644 "$stage"
    mv -f "$stage" "$HOME_JS"
    stage=""
    grep -q "F50 companion vowifi-absent" "$HOME_JS" && logger -t f50pro-local "companion: patched $HOME_JS (vowifi-absent)" || true
fi

# 主题模板：所有高级页顶栏加「简洁 / 高级」切换（mode-toggle.js?v=4）
HDR=/usr/share/ucode/luci/template/themes/f50v3/header.ut
if [ -f "$HDR" ]; then
    if grep -qE 'f50app/mode-toggle\.js\?v=[123]' "$HDR"; then
        sed -i -E 's#f50app/mode-toggle\.js\?v=[123]#f50app/mode-toggle.js?v=4#' "$HDR"
        logger -t f50pro-local "companion: bumped $HDR mode-toggle.js to v4" || true
    elif ! grep -q 'f50app/mode-toggle.js' "$HDR" && grep -q '</head>' "$HDR"; then
        sed -i 's#</head>#\t\t<script src="/luci-static/f50app/mode-toggle.js?v=4" defer></script>\n\t</head>#' "$HDR"
        grep -q 'f50app/mode-toggle.js' "$HDR" && logger -t f50pro-local "companion: patched $HDR" || true
    fi
fi

# 统一卡名展示文案（common.js slotName + sim.js 共用提示）：只改面向用户的中文文案，不改逻辑键
COMMON_JS=/www/luci-static/resources/mu300/common.js
if [ -f "$COMMON_JS" ]; then
    if grep -q "translate('外置 SIM')" "$COMMON_JS" || grep -q "translate('内置 SIM')" "$COMMON_JS"; then
        sed -i \
            -e "s#translate('外置 SIM')#translate('外置卡')#g" \
            -e "s#translate('内置 SIM')#translate('内置卡')#g" \
            "$COMMON_JS"
        logger -t f50pro-local "companion: patched $COMMON_JS (slotName)" || true
    fi
    if ! grep -q "'内置卡':" "$COMMON_JS" && grep -q "'内置 SIM':" "$COMMON_JS"; then
        stage="$COMMON_JS.tmp.$$"
        awk '/'\''内置 SIM'\'':/ { print; print "    '\''内置卡'\'': ['\''Built-in SIM'\'', '\''Dahili SIM'\''],"; print "    '\''外置卡'\'': ['\''External SIM'\'', '\''Harici SIM'\''],"; next } { print }' "$COMMON_JS" > "$stage"
        chown 0:0 "$stage"
        chmod 644 "$stage"
        mv -f "$stage" "$COMMON_JS"
        stage=""
        logger -t f50pro-local "companion: patched $COMMON_JS (i18n)" || true
    fi
fi
SIM_JS=/www/luci-static/resources/view/mu300/sim.js
if [ -f "$SIM_JS" ]; then
    if grep -q "外置 SIM 1 / 内置 SIM 1 共用" "$SIM_JS" || grep -q "内置 SIM 3 与内置 SIM 2 共用" "$SIM_JS"; then
        sed -i \
            -e "s#内置 SIM 3 与内置 SIM 2 共用逻辑卡槽 SIM2；外置 SIM 与内置 SIM 1 共用 SIM1。#内置卡 3 与内置卡 2 共用逻辑卡槽 SIM2；外置卡与内置卡 1 共用 SIM1。#" \
            -e "s#外置 SIM 1 / 内置 SIM 1 共用（主板原厂交叉接线）#外置卡 1 / 内置卡 1 共用（主板原厂交叉接线）#" \
            -e "s#外置 SIM 2 / 内置 SIM 2 共用#外置卡 2 / 内置卡 2 共用#" \
            "$SIM_JS"
        logger -t f50pro-local "companion: patched $SIM_JS (card labels)" || true
    fi
fi

# 伴侣应用账号（最小权限：仅开放 Mac 原生伴侣需要的 7 个方法）；密码哈希只在首次创建时由部署脚本写入
if ! uci -q show rpcd | grep -q "username='f50app'"; then
    logger -t f50pro-local "companion: rpcd login f50app missing (re-run deployment to recreate)" || true
fi

[ "$NEED_MENU" = 1 ] && rm -f /tmp/luci-indexcache* 2>/dev/null
if [ -f "$PENDING/companion-reload" ]; then
    /etc/init.d/rpcd reload >/dev/null 2>&1
    rm -f "$PENDING/companion-reload"
fi
exit 0

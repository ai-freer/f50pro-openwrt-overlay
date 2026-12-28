#!/bin/sh
# F50 伴侣界面（简洁首页 / f50app 接口 / PWA / 高级模式补丁）的幂等重放。
# 由 /etc/f50pro-local/apply.sh 在开机或 addon 同步后调用；可单独重复执行。
set -u
SRC=/etc/f50pro-local/files
NEED_RPCD=0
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
    [ -f "$SRC/$rel" ] || continue
    case "$rel" in
        usr/libexec/rpcd/f50app) want_mode=755 ;;
        *) want_mode=644 ;;
    esac
    chmod "$want_mode" "$SRC/$rel" 2>/dev/null || true
    cur_mode=$(stat -c '%a' "/$rel" 2>/dev/null || echo "")
    if [ ! -f "/$rel" ] || ! cmp -s "$SRC/$rel" "/$rel" || [ "$cur_mode" != "$want_mode" ]; then
        mkdir -p "$(dirname "/$rel")"
        cp -f "$SRC/$rel" "/$rel.tmp.$$" && chown 0:0 "/$rel.tmp.$$" && chmod "$want_mode" "/$rel.tmp.$$" && mv -f "/$rel.tmp.$$" "/$rel"
        case "$rel" in
            usr/libexec/rpcd/f50app) NEED_RPCD=1 ;;
            usr/share/rpcd/acl.d/*) NEED_RPCD=1 ;;
            usr/share/luci/menu.d/*) NEED_MENU=1 ;;
        esac
        logger -t f50pro-local "companion: applied /$rel (mode $want_mode)" || true
    fi
done

# 首次种子：设备档案（仅当文件不存在时写入，避免覆盖用户修改）
mkdir -p /etc/f50app && chmod 700 /etc/f50app
if [ ! -f /etc/f50app/devices.json ]; then
    (umask 077; printf '{}\n' > /etc/f50app/devices.json)
    chmod 600 /etc/f50app/devices.json
    logger -t f50pro-local "companion: seeded /etc/f50app/devices.json" || true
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
if [ -f "$MENU_JS" ] && grep -q "aliases: 'repeater 中继 上行'" "$MENU_JS"; then
    sed -i "s#aliases: 'repeater 中继 上行'#aliases: 'repeater 中继 上行 cell_only wifi_only cell_first wifi_first 仅流量卡 仅Wi-Fi中继 流量卡优先 Wi-Fi中继优先'#" "$MENU_JS"
    grep -q "cell_only wifi_only cell_first wifi_first" "$MENU_JS" && NEED_MENU=1 && logger -t f50pro-local "companion: patched $MENU_JS (mode aliases)" || true
fi
if [ -f "$MENU_JS" ] && grep -q "'纯 SIM 模式'" "$MENU_JS"; then
    sed -i "s#'纯 SIM 模式'#'仅流量卡 (cell_only)'#g" "$MENU_JS"
    logger -t f50pro-local "companion: patched $MENU_JS (mode label)" || true
fi

# 统一 4 种上网出口模式命名：wifi-repeater.js / f50pro-keys.js / home.js
REPEATER_JS=/www/luci-static/resources/view/network/wifi-repeater.js
if [ -f "$REPEATER_JS" ]; then
    if grep -qE 'Wi-Fi 中继（阻断蜂窝）|蜂窝数据（阻断 Wi-Fi）|Wi-Fi 优先（双网自动热备）|流量卡优先（双网自动热备）|出口已切换至蜂窝数据，|出口已切换至 Wi-Fi 中继，|已无极切换至蜂窝数据（Wi-Fi 上行已软件阻断）|已无极切换至 Wi-Fi 中继（蜂窝已软件阻断）' "$REPEATER_JS"; then
        sed -i \
            -e "s#'Wi-Fi 中继（阻断蜂窝）'#'仅 Wi-Fi 中继 (wifi_only)'#g" \
            -e "s#'蜂窝数据（阻断 Wi-Fi）'#'仅流量卡 (cell_only)'#g" \
            -e "s#'Wi-Fi 优先（双网自动热备）'#'Wi-Fi 中继优先 (wifi_first)'#g" \
            -e "s#'流量卡优先（双网自动热备）'#'流量卡优先 (cell_first)'#g" \
            -e "s#'出口已切换至蜂窝数据，#'出口已切换至「仅流量卡 (cell_only)」，#g" \
            -e "s#'出口已切换至 Wi-Fi 中继，#'出口已切换至「仅 Wi-Fi 中继 (wifi_only)」，#g" \
            -e "s#'已无极切换至蜂窝数据（Wi-Fi 上行已软件阻断）'#'已无极切换至「仅流量卡 (cell_only)」（Wi-Fi 上行已软件阻断）'#g" \
            -e "s#'已无极切换至 Wi-Fi 中继（蜂窝已软件阻断）'#'已无极切换至「仅 Wi-Fi 中继 (wifi_only)」（蜂窝已软件阻断）'#g" \
            "$REPEATER_JS"
        logger -t f50pro-local "companion: patched $REPEATER_JS (mode labels)" || true
    fi
fi

KEYS_JS=/www/luci-static/resources/view/system/f50pro-keys.js
if [ -f "$KEYS_JS" ]; then
    if grep -qE "live\.data_mode === 'wifi_only' \? '纯 Wi-Fi 中继'|'纯 Wi-Fi 中继'|'纯 SIM 流量'|切换至纯 Wi-Fi 中继|切换至纯 SIM 流量" "$KEYS_JS"; then
        sed -i \
            -e "s#live\.data_mode === 'wifi_only' ? '纯 Wi-Fi 中继' : (live\.data_mode === 'cell_only' ? '纯 SIM 卡流量' : (live\.data_mode || '--'))#({ wifi_only: '仅 Wi-Fi 中继 (wifi_only)', cell_only: '仅流量卡 (cell_only)', wifi_first: 'Wi-Fi 中继优先 (wifi_first)', cell_first: '流量卡优先 (cell_first)' }[live.data_mode] || live.data_mode || '--')#g" \
            -e "s#'纯 Wi-Fi 中继'#'仅 Wi-Fi 中继 (wifi_only)'#g" \
            -e "s#'纯 SIM 流量'#'仅流量卡 (cell_only)'#g" \
            -e "s#切换至纯 Wi-Fi 中继#切换至「仅 Wi-Fi 中继 (wifi_only)」#g" \
            -e "s#切换至纯 SIM 流量#切换至「仅流量卡 (cell_only)」#g" \
            "$KEYS_JS"
        logger -t f50pro-local "companion: patched $KEYS_JS (mode labels)" || true
    fi
fi

# 高级运行看板：设备上未安装 f50pro-vowifi 时不要把默认数据卡预设误锁为「待核验」
HOME_JS=/www/luci-static/resources/view/mu300/home.js
if [ -f "$HOME_JS" ] && ! grep -q "F50 companion vowifi-absent" "$HOME_JS" && grep -q "var callVowifiStatus = rpc.declare({ object: 'f50pro-vowifi'" "$HOME_JS"; then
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
    ' "$HOME_JS" > "$HOME_JS.tmp.$$" && chown 0:0 "$HOME_JS.tmp.$$" && chmod 644 "$HOME_JS.tmp.$$" && mv -f "$HOME_JS.tmp.$$" "$HOME_JS"
    grep -q "F50 companion vowifi-absent" "$HOME_JS" && logger -t f50pro-local "companion: patched $HOME_JS (vowifi-absent)" || true
fi
if [ -f "$HOME_JS" ]; then
    if grep -qE 'data-mode="wifi_only">Wi-Fi 中继</button>|data-mode="cell_only">蜂窝数据</button>|纯 SIM 待连接|「纯 Wi-Fi 中继」|纯 Wi-Fi 中继中|已无极切换至 Wi-Fi 中继（蜂窝已软件阻断）|已无极切换至蜂窝数据（Wi-Fi 上行已软件阻断）' "$HOME_JS"; then
        sed -i \
            -e 's#data-mode="wifi_only">Wi-Fi 中继</button>#data-mode="wifi_only">仅 Wi-Fi 中继 (wifi_only)</button>#g' \
            -e 's#data-mode="cell_only">蜂窝数据</button>#data-mode="cell_only">仅流量卡 (cell_only)</button>#g' \
            -e "s#'纯 SIM 待连接'#'仅流量卡 · 待连接'#g" \
            -e "s#「纯 Wi-Fi 中继」#「仅 Wi-Fi 中继 (wifi_only)」#g" \
            -e "s#'纯 Wi-Fi 中继中'#'仅 Wi-Fi 中继 (wifi_only) 中'#g" \
            -e "s#'已无极切换至 Wi-Fi 中继（蜂窝已软件阻断）'#'已无极切换至「仅 Wi-Fi 中继 (wifi_only)」（蜂窝已软件阻断）'#g" \
            -e "s#'已无极切换至蜂窝数据（Wi-Fi 上行已软件阻断）'#'已无极切换至「仅流量卡 (cell_only)」（Wi-Fi 上行已软件阻断）'#g" \
            "$HOME_JS"
        logger -t f50pro-local "companion: patched $HOME_JS (mode labels)" || true
    fi
fi

# 主题模板：所有高级页顶栏加「简洁 / 高级」切换（mode-toggle.js?v=5）
HDR=/usr/share/ucode/luci/template/themes/f50v3/header.ut
if [ -f "$HDR" ]; then
    if grep -qE 'f50app/mode-toggle\.js\?v=[1234]' "$HDR"; then
        sed -i -E 's#f50app/mode-toggle\.js\?v=[1234]#f50app/mode-toggle.js?v=5#' "$HDR"
        logger -t f50pro-local "companion: bumped $HDR mode-toggle.js to v5" || true
    elif ! grep -q 'f50app/mode-toggle.js' "$HDR" && grep -q '</head>' "$HDR"; then
        sed -i 's#</head>#\t\t<script src="/luci-static/f50app/mode-toggle.js?v=5" defer></script>\n\t</head>#' "$HDR"
        grep -q 'f50app/mode-toggle.js' "$HDR" && logger -t f50pro-local "companion: patched $HDR" || true
    fi
fi

# 修补 /usr/libexec/rpcd/f50pro-repeater：支持 32 槽位记忆密码回查与连接后自动入库
REP_RPCD=/usr/libexec/rpcd/f50pro-repeater
if [ -f "$REP_RPCD" ] && ! grep -q 'F50 wifi-profiles hook' "$REP_RPCD"; then
    awk '
        /if \(length\(key\) == 0 && secs\.sta && secs\.sta\.ssid == ssid && length\(secs\.sta\.key \|\| '\'''\''\) >= 8\) \{/ {
            print "        /* F50 wifi-profiles hook */"
            print "        if (length(key) == 0) {"
            print "            let _wp_raw = fs.readfile(\"/etc/f50app/wifi-profiles.json\");"
            print "            if (_wp_raw) { try { let _wp = json(_wp_raw); if (type(_wp?.profiles) == \"array\") { for (let _p in _wp.profiles) { if (_p && _p.ssid == ssid && length(_p.key || \"\") >= 8) { key = _p.key; break; } } } } catch (e) {} }"
            print "        }"
            print
            next
        }
        /c\.commit\('\''wireless'\''\);/ && in_connect {
            print
            print "        system(\"/opt/mu300/bin/f50pro-wifi-profiles sync-from-uci >/dev/null 2>&1\");"
            next
        }
        /^function do_connect\(/ { in_connect = 1 }
        /^function do_disconnect\(/ { in_connect = 0 }
        { print }
    ' "$REP_RPCD" > "$REP_RPCD.tmp.$$"
    if grep -q 'F50 wifi-profiles hook' "$REP_RPCD.tmp.$$" && /usr/bin/ucode "$REP_RPCD.tmp.$$" list >/dev/null 2>&1; then
        chown 0:0 "$REP_RPCD.tmp.$$" && chmod 755 "$REP_RPCD.tmp.$$" && mv -f "$REP_RPCD.tmp.$$" "$REP_RPCD"
        NEED_RPCD=1
        logger -t f50pro-local "companion: patched $REP_RPCD (wifi-profiles hook)" || true
    else
        rm -f "$REP_RPCD.tmp.$$"
        logger -t f50pro-local "companion: WARN refused invalid patch for $REP_RPCD" || true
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
        awk '/'\''内置 SIM'\'':/ { print; print "    '\''内置卡'\'': ['\''Built-in SIM'\'', '\''Dahili SIM'\''],"; print "    '\''外置卡'\'': ['\''External SIM'\'', '\''Harici SIM'\''],"; next } { print }' "$COMMON_JS" > "$COMMON_JS.tmp.$$" && chown 0:0 "$COMMON_JS.tmp.$$" && chmod 644 "$COMMON_JS.tmp.$$" && mv -f "$COMMON_JS.tmp.$$" "$COMMON_JS"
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

if [ -x /opt/mu300/bin/f50pro-wifi-profiles ]; then
    /opt/mu300/bin/f50pro-wifi-profiles sync-from-uci >/dev/null 2>&1 || true
fi
[ "$NEED_MENU" = 1 ] && rm -f /tmp/luci-indexcache* 2>/dev/null
[ "$NEED_RPCD" = 1 ] && /etc/init.d/rpcd restart >/dev/null 2>&1
exit 0

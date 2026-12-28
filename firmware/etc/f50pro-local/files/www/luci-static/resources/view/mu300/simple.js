'use strict';
'require view';
'require rpc';
'require mu300.refresh as R';
'require mu300.common as M';
'require mu300.sim-core as SimCore';

/* ==========================================================================
 * F50 Pro 简洁首页（admin/home）
 * - 一屏回答：现在用哪张卡、网络好不好、谁连着、开了什么
 * - 数据：f50app.summary（5 秒，页面隐藏时停止）+ mu300rates.rates（2 秒，算实时速率）
 * - 切卡沿用详细看板的护栏：实时回读双通道 → data_sim_set → 轮询任务 → 回读核验
 * - 高级功能全部留在「运行看板」（admin/dashboard）和原有菜单
 * ========================================================================== */

var callSummary = rpc.declare({ object: 'f50app', method: 'summary', expect: { '': {} } });
var callHistory = rpc.declare({ object: 'f50app', method: 'history', params: ['card'], expect: { '': {} } });
var callDeviceSet = rpc.declare({ object: 'f50app', method: 'device_set', params: ['mac', 'name', 'owner'], expect: { '': {} } });
var callBalanceQuery = rpc.declare({ object: 'f50app', method: 'balance_query', params: ['card'], expect: { '': {} } });
var callBalanceGet = rpc.declare({ object: 'f50app', method: 'balance_get', params: ['card'], expect: { '': {} } });
var callRouteMode = rpc.declare({ object: 'f50app', method: 'route_mode', params: ['mode'], expect: { '': {} } });
var callService = rpc.declare({ object: 'f50app', method: 'service', params: ['name', 'on'], expect: { '': {} } });
var callNetcheck = rpc.declare({ object: 'f50app', method: 'netcheck', nobatch: true, expect: { '': {} } });
var callCameraCheck = rpc.declare({ object: 'f50app', method: 'cameracheck', nobatch: true, expect: { '': {} } });
var callWifiProfiles = rpc.declare({ object: 'f50app', method: 'wifi_profiles', params: ['scan'], nobatch: true, expect: { '': {} } });
var callWifiProfileSave = rpc.declare({ object: 'f50app', method: 'wifi_profile_save', params: ['ssid', 'key', 'encryption', 'band', 'note', 'pinned', 'connect'], nobatch: true, expect: { '': {} } });
var callWifiProfileUse = rpc.declare({ object: 'f50app', method: 'wifi_profile_use', params: ['ssid', 'connect'], nobatch: true, expect: { '': {} } });
var callWifiProfileDelete = rpc.declare({ object: 'f50app', method: 'wifi_profile_delete', params: ['ssid'], nobatch: true, expect: { '': {} } });
var callProbe = rpc.declare({ object: 'f50pro-repeater', method: 'probe_sims', nobatch: true, expect: { '': {} } });
var callProbeStatus = rpc.declare({ object: 'f50pro-repeater', method: 'status', nobatch: true, expect: { '': {} } });
var callRates = rpc.declare({ object: 'mu300rates', method: 'rates', nobatch: true, expect: { '': {} } });
var callPhysicalSim = rpc.declare({ object: 'mu300dash', method: 'physical_sim_get', nobatch: true, expect: { '': {} } });
var callDataSimSet = rpc.declare({ object: 'mu300dash', method: 'data_sim_set', params: ['target'], nobatch: true, expect: { '': {} } });
var callDataSimStatus = rpc.declare({ object: 'mu300dash', method: 'data_sim_status', params: ['id'], nobatch: true, expect: { '': {} } });
var callVowifiStatus = rpc.declare({ object: 'f50pro-vowifi', method: 'status', nobatch: true });

var CSS = [
'html.f50-simple .f50-rail, html.f50-simple .f50-sider, html.f50-simple .f50-header, html.f50-simple #f50-subhub, html.f50-simple #tabmenu, html.f50-simple .f50-mobile-tabbar, html.f50-simple #f50-mobile-tabbar { display: none !important; }',
'html.f50-simple .f50-main { margin-left: 0 !important; }',
'html.f50-simple .f50-content-inner { max-width: 1180px; margin: 0 auto; }',
'.fs { --fs-ink: var(--f50-accent, #141A33); --fs-on-ink: var(--f50-on-accent, #fff); --fs-card: var(--f50-card, #fff); --fs-inset: var(--f50-inset, #F3F5FA);',
'  --fs-line: var(--f50-border-subtle, #E6ECF5); --fs-border: var(--f50-border, #D8DFEB); --fs-t1: var(--f50-text, #141A33); --fs-t2: var(--f50-text-2, #525C72); --fs-t3: var(--f50-text-3, #58647A);',
'  color: var(--fs-t1); font-variant-numeric: tabular-nums; padding: 18px 8px 28px;',
'  --fs-sw-on: #141A33; --fs-sw-off: #CBD3E0; --fs-knob-on: #fff; --fs-knob-off: #fff; --fs-seg-on: var(--fs-card); }',
'html[data-theme="dark"] .fs { --fs-sw-on: #4F7BFF; --fs-sw-off: #36435E; --fs-knob-on: #FFFFFF; --fs-knob-off: #93A1BC; --fs-seg-on: #33415F; }',
'.fs-topr .f50-theme-seg { display: inline-flex; }',
'html.f50-simple .mud-dlg-btns .mud-btn[data-r="1"] { background: #141A33 !important; color: #fff !important; border-color: #141A33 !important; font-weight: 600 !important; }',
'html.f50-simple[data-theme="dark"] .mud-dlg-btns .mud-btn[data-r="1"] { background: #4F7BFF !important; color: #fff !important; border-color: #4F7BFF !important; }',
'html.f50-simple .mud-dlg-btns .mud-btn.warn[data-r="1"] { background: #B4233F !important; border-color: #B4233F !important; color: #fff !important; }',
'.fs-top { display: flex; align-items: center; justify-content: space-between; gap: 12px; margin-bottom: 16px; }',
'.fs-brand { display: flex; align-items: baseline; gap: 10px; min-width: 0; }',
'.fs-brand b { font-size: 22px; font-weight: 600; letter-spacing: -0.02em; white-space: nowrap; }',
'.fs-brand span { color: var(--fs-t3); font-size: 13px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }',
'.fs-topr { display: flex; align-items: center; gap: 8px; }',
'.fs-mode { display: inline-flex; background: var(--f50-ch-tray, #E3E8F0); border-radius: 999px; padding: 4px; }',
'.fs-mode a { padding: 7px 16px; border-radius: 999px; font-size: 13px; color: var(--fs-t2); text-decoration: none; }',
'.fs-mode a.on { background: var(--fs-seg-on); color: var(--fs-t1); font-weight: 600; box-shadow: 0 1px 3px rgba(20,26,51,.12); }',
'.fs-out { width: 36px; height: 36px; border-radius: 50%; display: grid; place-items: center; color: var(--fs-t3); }',
'.fs-out svg { width: 18px; height: 18px; fill: none; stroke: currentColor; stroke-width: 1.8; stroke-linecap: round; stroke-linejoin: round; }',
'.fs-grid { display: grid; grid-template-columns: repeat(12, minmax(0, 1fr)); gap: 14px; }',
'.fs-grid > * { min-width: 0; }',
'.fs-card { background: var(--fs-card); border-radius: 28px; padding: 22px 24px; border: 1px solid var(--fs-line); }',
'#maincontent .fs-card h2 { font-size: 17px; line-height: 1.4; letter-spacing: 0; font-weight: 600; display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 6px 10px; margin: 0 0 14px; }',
'#maincontent .fs-card h2 small { font-size: 13px; font-weight: 400; color: var(--fs-t3); text-align: right; }',
'.fs-12 { grid-column: span 12; } .fs-6 { grid-column: span 6; }',
'.fs-stack { display: flex; flex-direction: column; gap: 14px; }',
'.fs-stack > [data-k="devs"] { flex: 1; }',
'.fs-muted { color: var(--fs-t3); font-size: 13px; }',
'.fs-hero { display: grid; grid-template-columns: 1.25fr 1fr; gap: 28px; align-items: center; padding: 26px 28px; }',
'.fs-who { display: flex; align-items: center; gap: 10px; margin-bottom: 6px; font-size: 13px; font-weight: 600; color: var(--f50-success, #25653C); }',
'.fs-who.down { color: var(--f50-danger, #9E293F); }',
'.fs-pos { margin-left: 2px; padding: 1px 9px; border-radius: 999px; background: var(--fs-inset); color: var(--fs-t2); font-weight: 600; font-size: 12px; }',
'.fs-dot { width: 9px; height: 9px; border-radius: 50%; background: currentColor; box-shadow: 0 0 0 4px color-mix(in srgb, currentColor 18%, transparent); }',
'.fs-carrier { font-size: 40px; font-weight: 600; letter-spacing: -0.03em; line-height: 1.12; }',
'.fs-net { margin-top: 6px; color: var(--fs-t2); display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }',
'.fs-bars { display: inline-flex; align-items: flex-end; gap: 3px; height: 16px; }',
'.fs-bars i { width: 5px; background: var(--fs-ink); border-radius: 2px; } .fs-bars i.off { background: var(--fs-border); }',
'.fs-chip { display: inline-flex; align-items: center; height: 26px; padding: 0 11px; border-radius: 999px; font-size: 13px; border: 1px solid var(--fs-border); color: var(--fs-t2); }',
'.fs-chip.warn { color: var(--f50-warning, #785311); background: var(--f50-warning-soft, #FFF4DC); border-color: var(--f50-warning-border, #EBD095); }',
'.fs-chip.bad { color: var(--f50-danger, #9E293F); background: var(--f50-danger-soft, #FDECEF); border-color: var(--f50-danger-border, #F0C2CB); }',
'.fs-speed { display: flex; gap: 28px; margin-top: 22px; }',
'.fs-speed div { display: flex; flex-direction: column; gap: 2px; }',
'.fs-speed b { font-size: 30px; font-weight: 600; letter-spacing: -0.02em; }',
'.fs-speed b em { font-style: normal; font-size: 13px; color: var(--fs-t3); font-weight: 400; margin-left: 4px; }',
'.fs-usage { background: var(--fs-inset); border-radius: 22px; padding: 18px 20px; display: grid; gap: 16px; }',
'.fs-mrow { display: flex; justify-content: space-between; align-items: baseline; gap: 8px; flex-wrap: wrap; margin-bottom: 7px; }',
'.fs-mrow b { font-size: 22px; font-weight: 600; letter-spacing: -0.02em; }',
'.fs-mrow b span { font-size: 13px; color: var(--fs-t3); font-weight: 400; }',
'.fs-meter { height: 8px; border-radius: 999px; background: var(--fs-border); overflow: hidden; }',
'.fs-meter i { display: block; height: 100%; border-radius: inherit; background: var(--fs-ink); min-width: 6px; }',
'.fs-meter i.warn { background: var(--f50-warning, #B7791F); } .fs-meter i.bad { background: var(--f50-danger, #9E293F); }',
'.fs-seg { display: grid; grid-template-columns: 1fr 1fr; background: var(--fs-inset); border-radius: 18px; padding: 5px; gap: 5px; }',
'.fs-seg button { font: inherit; border: 0; background: transparent; border-radius: 14px; padding: 13px 10px; color: var(--fs-t2); display: flex; flex-direction: column; align-items: center; gap: 2px; cursor: pointer; }',
'.fs-seg button.on { background: var(--fs-seg-on); color: var(--fs-t1); font-weight: 600; box-shadow: 0 1px 4px rgba(20,26,51,.12); }',
'.fs-seg button small { font-size: 13px; font-weight: 400; color: var(--fs-t3); }',
'.fs-seg button:disabled { opacity: .55; cursor: default; }',
'.fs-row { display: flex; align-items: center; justify-content: space-between; gap: 14px; padding: 14px 2px 0; }',
'.fs-row ~ .fs-row { border-top: 1px solid var(--fs-line); margin-top: 14px; }',
'.fs-row .t .fs-muted, .fs-svc .t .fs-muted { text-wrap: pretty; }',
'.fs-row .t b, .fs-svc .t b, .fs-dev .t b { display: block; font-weight: 600; }',
'.fs-sw { width: 46px; height: 28px; border-radius: 999px; background: var(--fs-sw-off); position: relative; flex: none; border: 0; cursor: pointer; padding: 0; transition: background .18s; }',
'.fs-sw::after { content: ""; position: absolute; top: 3px; left: 3px; width: 22px; height: 22px; border-radius: 50%; background: var(--fs-knob-off); box-shadow: 0 1px 3px rgba(0,0,0,.25); transition: left .18s, background .18s; }',
'.fs-sw.on { background: var(--fs-sw-on); } .fs-sw.on::after { left: 21px; background: var(--fs-knob-on); } .fs-sw:disabled { opacity: .5; cursor: default; }',
'.fs-sw:focus-visible { outline: 2px solid var(--f50-focus, #4054B2); outline-offset: 2px; }',
'.fs-sims { display: flex; flex-direction: column; gap: 12px; }',
'.fs-ch { background: var(--fs-inset); border-radius: 22px; padding: 10px 12px 12px; }',
'.fs-ch-hd { display: flex; justify-content: space-between; align-items: baseline; gap: 8px; padding: 2px 6px 8px; font-size: 13px; font-weight: 600; color: var(--fs-t2); }',
'.fs-ch-hd small { font-weight: 500; color: var(--fs-t3); font-size: 12px; }',
'.fs-ch-row { display: grid; grid-template-columns: minmax(0, 1fr) auto minmax(0, 1fr); align-items: stretch; gap: 10px; }',
'.fs-ch-row.single { grid-template-columns: minmax(0, 1fr); }',
'.fs-xor { align-self: center; width: 28px; height: 28px; border-radius: 50%; display: grid; place-items: center; border: 1px solid var(--fs-border); color: var(--fs-t2); font-size: 14px; background: var(--fs-card); flex: none; }',
'.fs-sim { border-radius: 22px; padding: 18px; border: 1px solid var(--fs-border); display: flex; flex-direction: column; gap: 8px; min-height: 172px; }',
'.fs-ch .fs-sim { background: var(--fs-card); min-height: 150px; padding: 15px 16px; }',
'.fs-sim.empty, .fs-ch .fs-sim.empty { border-style: dashed; background: transparent; justify-content: flex-start; opacity: .75; }',
'.fs-sim.empty .nm { color: var(--fs-t2); }',
'.fs-sim.off .nm { color: var(--fs-t2); }',
'.fs-sim.active { border: 1.5px solid var(--fs-ink); box-shadow: 0 6px 18px rgba(20,26,51,.08); }',
'.fs-sim .hd { display: flex; justify-content: space-between; align-items: center; gap: 8px; }',
'.fs-sim .nm { font-size: 17px; font-weight: 600; }',
'.fs-sim .st { font-size: 13px; color: var(--fs-t2); line-height: 1.6; }',
'.fs-sim .st b { color: var(--fs-t1); font-weight: 600; }',
'.fs-nw { white-space: nowrap; }',
'.fs-sim .ac { margin-top: auto; }',
'.fs-btn { font: inherit; font-size: 13px; font-weight: 600; height: 36px; padding: 0 16px; border-radius: 999px; border: 1px solid var(--f50-border-strong, #C2CDDF); background: var(--fs-card); color: var(--fs-t1); cursor: pointer; display: inline-flex; align-items: center; gap: 6px; text-decoration: none; white-space: nowrap; flex: none; }',
'.fs-btn:disabled { opacity: .5; cursor: default; }',
'.fs-tag { font-size: 12px; padding: 2px 9px; border-radius: 999px; background: var(--fs-inset); color: var(--fs-t2); white-space: nowrap; }',
'.fs-tag.on { background: var(--fs-ink); color: var(--fs-on-ink); }',
'.fs-tag.pool { background: var(--f50-accent-soft, #EAF2FF); color: var(--f50-accent-strong, #2B56C5); }',
'.fs-note { margin-top: 12px; padding: 10px 14px; border-radius: 14px; background: var(--fs-inset); font-size: 13px; color: var(--fs-t2); }',
'.fs-devs { max-height: 178px; overflow-y: auto; margin: 0 -8px; padding: 0 8px; scrollbar-width: thin; }',
'.fs-devs .fs-dev { margin: 0; }',
'.fs-devs.more:not(.at-end) { -webkit-mask-image: linear-gradient(to bottom, #000 0%, #000 80%, rgba(0,0,0,.68) 92%, rgba(0,0,0,.24) 100%); mask-image: linear-gradient(to bottom, #000 0%, #000 80%, rgba(0,0,0,.68) 92%, rgba(0,0,0,.24) 100%); }',
'.fs-dev, .fs-svc { display: flex; align-items: center; gap: 12px; padding: 11px 0; }',
'.fs-dev { cursor: pointer; padding: 10px 8px; margin: 0 -8px; border-radius: 14px; transition: background .15s; }',
'.fs-dev:hover { background: var(--fs-inset); }',
'.fs-dev + .fs-dev { border-top: 1px solid var(--fs-line); border-top-left-radius: 0; border-top-right-radius: 0; }',
'.fs-dev:hover + .fs-dev { border-top-color: transparent; }',
'.fs-dev .t, .fs-svc .t { flex: 1; min-width: 0; }',
'.fs-tag.me { background: var(--f50-accent-soft, #EAF2FF); color: var(--f50-accent-strong, #2B56C5); }',
'.fs-tag.guest { background: var(--f50-warning-soft, #FFF4DC); color: var(--f50-warning, #785311); }',
'.fs-tag.un { background: transparent; border: 1px solid var(--fs-border); color: var(--fs-t3); }',
'.fs-bal { display: flex; align-items: center; flex-wrap: wrap; gap: 6px 8px; margin-top: 4px; font-size: 13px; color: var(--fs-t2); }',
'.fs-bal b { color: var(--fs-t1); font-weight: 600; }',
'.fs-link-btn { font: inherit; font-size: 12.5px; font-weight: 600; border: 0; background: none; color: var(--f50-link, #2B56C5); cursor: pointer; padding: 0; }',
'.fs-link-btn:disabled { opacity: .5; cursor: default; }',
'.fs-bal-msg { font-size: 12.5px; color: var(--fs-t2); margin-top: 3px; line-height: 1.45; }',
'.fs-trend-hd { display: flex; align-items: center; justify-content: space-between; gap: 12px; flex-wrap: wrap; margin-bottom: 14px; }',
'#maincontent .fs-trend-hd h2 { margin: 0; }',
'.fs-tseg { display: inline-flex; background: var(--fs-inset); border-radius: 999px; padding: 3px; gap: 2px; flex-wrap: wrap; }',
'.fs-tseg button { font: inherit; font-size: 12.5px; border: 0; background: transparent; color: var(--fs-t2); padding: 5px 12px; border-radius: 999px; cursor: pointer; white-space: nowrap; }',
'.fs-tseg button.on { background: var(--fs-seg-on); color: var(--fs-t1); font-weight: 600; box-shadow: 0 1px 3px rgba(20,26,51,.12); }',
'.fs-chart { width: 100%; height: 162px; display: block; }',
'.fs-chart-x { display: flex; justify-content: space-between; font-size: 12px; color: var(--fs-t3); margin-top: 6px; padding: 0 2px; }',
'.fs-chart rect.bar { fill: var(--fs-ink); transition: opacity .15s; }',
'html[data-theme="dark"] .fs-chart rect.bar { fill: #7EA2FF; }',
'.fs-chart rect.bar.today { fill: var(--f50-link, #2B56C5); }',
'html[data-theme="dark"] .fs-chart rect.bar.today { fill: #FFFFFF; }',
'.fs-chart rect.bar.zero { fill: var(--fs-line); }',
'.fs-chart rect.bar:hover { opacity: .78; }',
'.fs-chart line.grid { stroke: var(--fs-line); stroke-width: 1; }',
'.fs-chart line.cap { stroke: var(--f50-warning, #B7791F); stroke-width: 1.25; stroke-dasharray: 4 4; }',
'.fs-chart text { fill: var(--fs-t3); font-size: 11px; }',
'.fs-trend-stat { margin-top: 10px; font-size: 13px; color: var(--fs-t2); }',
'.fs-trend-stat b { color: var(--fs-t1); font-weight: 600; }',
'.fs-months { display: grid; grid-template-columns: repeat(auto-fit, minmax(92px, 1fr)); gap: 8px; margin-top: 12px; }',
'.fs-months div { background: var(--fs-inset); border-radius: 12px; padding: 8px 10px; font-size: 12.5px; color: var(--fs-t3); }',
'.fs-months div b { display: block; font-size: 14px; color: var(--fs-t1); font-weight: 600; margin-top: 2px; }',
'.fs-edit { display: grid; gap: 12px; margin-top: 8px; text-align: left; }',
'.fs-edit label { display: grid; gap: 5px; font-size: 13px; color: var(--fs-t2); }',
'.fs-edit input[type="text"] { width: 100%; box-sizing: border-box; font: inherit; font-size: 14px; padding: 9px 12px; border-radius: 12px; border: 1px solid var(--f50-input-border, #7F8B9F); background: var(--f50-input-bg, #F3F5FA); color: var(--fs-t1); }',
'.fs-edit input[type="password"], .fs-edit select { width: 100%; box-sizing: border-box; font: inherit; font-size: 14px; padding: 9px 12px; border-radius: 12px; border: 1px solid var(--f50-input-border, #7F8B9F); background: var(--f50-input-bg, #F3F5FA); color: var(--fs-t1); }',
'.fs-wlist { display: grid; gap: 10px; max-height: 58vh; overflow-y: auto; text-align: left; margin-top: 6px; padding-right: 2px; }',
'.fs-wbar { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; justify-content: space-between; }',
'.fs-wrow { display: flex; align-items: center; justify-content: space-between; gap: 10px; padding: 10px 12px; border-radius: 14px; border: 1px solid var(--fs-line); background: var(--fs-inset); }',
'.fs-wrow .m { min-width: 0; flex: 1; }',
'.fs-wrow .m b { display: flex; align-items: center; flex-wrap: wrap; gap: 6px; font-size: 14px; word-break: break-word; }',
'.fs-wrow .m small { display: block; font-size: 12px; color: var(--fs-t3); margin-top: 3px; }',
'.fs-wacts { display: flex; flex-wrap: wrap; gap: 6px; flex: none; justify-content: flex-end; }',
'.fs-wacts .fs-btn { height: 30px; padding: 0 11px; font-size: 12.5px; }',
'.fs-wform { display: grid; gap: 10px; padding: 12px; border-radius: 14px; border: 1px solid var(--fs-border); background: var(--fs-card); }',
'.fs-wform-grid { display: grid; grid-template-columns: 1fr 1fr; gap: 8px; }',
'.fs-wform label { display: grid; gap: 4px; font-size: 12.5px; color: var(--fs-t2); }',
'.fs-wsec { font-size: 12.5px; font-weight: 600; color: var(--fs-t2); margin-top: 4px; }',
'.fs-edit-own { display: grid; grid-template-columns: repeat(2, 1fr); gap: 6px; background: var(--fs-inset); padding: 4px; border-radius: 12px; }',
'.fs-edit-own button { font: inherit; font-size: 13px; border: 0; border-radius: 9px; padding: 7px 6px; background: transparent; color: var(--fs-t2); cursor: pointer; }',
'.fs-edit-own button.on { background: var(--fs-seg-on); color: var(--fs-t1); font-weight: 600; box-shadow: 0 1px 3px rgba(20,26,51,.12); }',
'.fs-svc + .fs-svc { border-top: 1px solid var(--fs-line); }',
'.fs-svc:first-of-type { padding-top: 4px; }',
'.fs-svc:last-child { padding-bottom: 2px; }',
'.fs-ico { width: 38px; height: 38px; border-radius: 12px; background: var(--fs-inset); display: grid; place-items: center; flex: none; }',
'.fs-ico svg { width: 20px; height: 20px; stroke: var(--fs-t1); fill: none; stroke-width: 1.7; stroke-linecap: round; stroke-linejoin: round; }',
'.fs-check { display: grid; grid-template-columns: repeat(auto-fit, minmax(96px, 1fr)); gap: 8px; margin-top: 12px; }',
'.fs-check div { background: var(--fs-inset); border-radius: 12px; padding: 8px 10px; font-size: 13px; }',
'.fs-check div b { display: block; font-size: 15px; overflow-wrap: anywhere; } .fs-check .fs-home { grid-column: 1 / -1; }',
'.fs-foot { display: flex; justify-content: space-between; align-items: center; gap: 8px; margin-top: 16px; padding: 0 6px; flex-wrap: wrap; }',
'.fs-foot a { color: var(--f50-link, #2B56C5); text-decoration: none; font-size: 13px; font-weight: 600; }',
'@media (min-width: 1101px) { .fs-grid > [data-k="hero"] { grid-column: span 6; grid-template-columns: 1fr; grid-template-rows: auto 1fr; align-content: stretch; } .fs-grid > [data-k="hero"] > .fs-usage { align-self: end; } .fs-grid > [data-k="sims"] { grid-column: span 6; } }',
'@media (max-width: 900px) { .fs-6 { grid-column: span 12; } .fs-sim { min-height: 0; } }',
'@media (max-width: 640px) {',
'  .fs { padding: 10px 0 24px; } .fs-brand span { display: none; } .fs-grid { gap: 12px; } .fs-stack { gap: 12px; }',
'  .fs-topr { gap: 6px; } .fs-mode a { padding: 6px 12px; } .fs-out { width: 30px; }',
'  .fs-card { padding: 18px; border-radius: 24px; } #maincontent .fs-card h2 small { display: none; }',
'  .fs-hero { grid-template-columns: 1fr; gap: 18px; padding: 20px 18px; }',
'  .fs-carrier { font-size: 32px; } .fs-speed { margin-top: 16px; } .fs-speed b { font-size: 26px; } .fs-mrow b { font-size: 19px; }',
'  .fs-sim { display: grid; grid-template-columns: 1fr auto; align-items: center; gap: 4px 12px; padding: 14px 16px; }',
'  .fs-sim .hd { grid-column: 1 / -1; } .fs-sim .st { grid-column: 1; } .fs-sim .ac { margin: 0; grid-column: 2; grid-row: 2; }',
'  .fs-check { grid-template-columns: 1fr; }',
'  .fs-ch-row { grid-template-columns: 1fr; gap: 8px; } .fs-xor { display: none; }',
'  .fs-sim.empty { display: flex; flex-direction: row; align-items: center; justify-content: space-between; padding: 10px 16px; }',
'  .fs-sim.empty .hd { flex: 1; }',
'  .fs-chart { height: 126px; }',
'}'
].join('\n');

var ICON = {
	laptop: '<svg viewBox="0 0 24 24"><rect x="4" y="5" width="16" height="11" rx="1.5"/><path d="M2 19h20"/></svg>',
	phone: '<svg viewBox="0 0 24 24"><rect x="7" y="3" width="10" height="18" rx="2.5"/><path d="M11 18h2"/></svg>',
	watch: '<svg viewBox="0 0 24 24"><rect x="7" y="6" width="10" height="12" rx="3"/><path d="M9 6l1-3h4l1 3M9 18l1 3h4l1-3"/></svg>',
	usb: '<svg viewBox="0 0 24 24"><path d="M12 3v14M8 7l4-4 4 4M7 13v2a2 2 0 0 0 2 2h6a2 2 0 0 0 2-2v-2M12 21v-4"/></svg>',
	device: '<svg viewBox="0 0 24 24"><rect x="5" y="4" width="14" height="16" rx="2"/><path d="M9 17h6"/></svg>',
	home: '<svg viewBox="0 0 24 24"><path d="M4 11l8-6 8 6v8a1 1 0 0 1-1 1h-4v-6h-6v6H5a1 1 0 0 1-1-1z"/></svg>',
	globe: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="8"/><path d="M4 12h16M12 4c2.5 2.5 2.5 13.5 0 16M12 4c-2.5 2.5-2.5 13.5 0 16"/></svg>',
	out: '<svg viewBox="0 0 24 24"><path d="M15 4h3a2 2 0 0 1 2 2v12a2 2 0 0 1-2 2h-3M10 16l-4-4 4-4M6 12h10"/></svg>'
};

var SIM_STATUS = { unregistered: '上次未注册', no_sim: '没有插卡', invalid: '卡片无效' };

/* 与主题顶栏同一套外观切换：点击由主题的全局委托处理（f50.theme），状态由 f50SyncThemeUI 同步 */
var THEME_SEG = '<div class="f50-theme-seg" role="group" aria-label="外观主题切换">' +
	'<button type="button" data-theme-opt="system" title="跟随系统" aria-label="跟随系统"><svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><rect x="2" y="2.5" width="12" height="8.5" rx="1.6"/><path d="M5.5 13.5h5M8 11v2.5"/></svg></button>' +
	'<button type="button" data-theme-opt="light" title="浅色" aria-label="浅色"><svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"><circle cx="8" cy="8" r="3"/><path d="M8 1.5v1.6M8 12.9v1.6M1.5 8h1.6M12.9 8h1.6M3.4 3.4l1.1 1.1M11.5 11.5l1.1 1.1M12.6 3.4l-1.1 1.1M4.5 11.5l-1.1 1.1"/></svg></button>' +
	'<button type="button" data-theme-opt="dark" title="暗夜" aria-label="暗夜"><svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M13.2 9.8A5.6 5.6 0 0 1 6.2 2.8a5.7 5.7 0 1 0 7 7z"/></svg></button></div>';

function cameraText(item) {
	if (item && item.reason === 'ok' && !(item.width > 0 && item.height > 0 && item.ms > 0)) return '未验证';
	return diagnosticText(item);
}
function diagnosticText(item) {
	if (!item || !item.reason || typeof item.text !== 'string' || !item.text ||
	    (item.reason === 'ok') !== (item.ok === true || item.ok === 1)) return '未验证';
	return esc(item.text);
}
function esc(s) {
	return String(s == null ? '' : s).replace(/[&<>"']/g, function(c) {
		return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
	});
}
function bytes(n) { return n == null ? '—' : M.fmtTrafficBytes(n); }
function gb(n) { return n ? (Math.round(n / 1e8) / 10) + ' GB' : '—'; }
function mbps(bps) {
	if (bps == null || !isFinite(bps)) return '—';
	var v = bps * 8 / 1e6;
	if (v < 0.01) return '0';
	return v >= 100 ? v.toFixed(0) : v >= 1 ? v.toFixed(1) : v.toFixed(2);
}
function pct(used, limit) { return limit > 0 ? Math.min(100, Math.max(0.4, used / limit * 100)) : 0; }
function meterCls(p) { return p >= 100 ? 'bad' : p >= 80 ? 'warn' : ''; }
function resetLabel(cycleEnd) {
	var m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(cycleEnd || '');
	return m ? (Number(m[2]) + ' 月 ' + Number(m[3]) + ' 日重置') : '';
}
function agoLabel(ts) {
	if (!ts) return '';
	var d = Math.max(0, Math.floor(Date.now() / 1000 - ts));
	if (d < 60) return '刚刚';
	if (d < 3600) return Math.floor(d / 60) + ' 分钟前';
	if (d < 86400) return Math.floor(d / 3600) + ' 小时前';
	return Math.floor(d / 86400) + ' 天前';
}
function bars(n) {
	var h = [5, 9, 13, 16], s = '<span class="fs-bars" aria-label="信号 ' + n + ' 格">';
	for (var i = 0; i < 4; i++) s += '<i class="' + (i < n ? '' : 'off') + '" style="height:' + h[i] + 'px"></i>';
	return s + '</span>';
}
function wifiLabel(sig) {
	if (sig == null) return '';
	return sig >= -55 ? '信号很好' : sig >= -67 ? '信号良好' : sig >= -80 ? '信号一般' : '信号较差';
}
function devIcon(c) {
	var n = (c.name || '').toLowerCase();
	if (c.via === 'usb') return ICON.usb;
	if (/watch/.test(n)) return ICON.watch;
	if (/iphone|android|phone|pixel|xiaomi|huawei|honor|oppo|vivo/.test(n)) return ICON.phone;
	if (/mac|book|pc|laptop|desktop|win/.test(n)) return ICON.laptop;
	return ICON.device;
}
var MODE_LABELS = {
	cell_only: '仅流量卡 (cell_only)',
	wifi_only: '仅 Wi-Fi 中继 (wifi_only)',
	cell_first: '流量卡优先 (cell_first)',
	wifi_first: 'Wi-Fi 中继优先 (wifi_first)'
};
function modeName(raw) {
	return MODE_LABELS[raw] || raw || '未知';
}
function modeOf(m) {
	return {
		primary: (m === 'wifi_first' || m === 'wifi_only') ? 'wifi' : 'cell',
		auto: !(m === 'wifi_only' || m === 'cell_only')
	};
}

return view.extend({
	handleSaveApply: null, handleSave: null, handleReset: null,

	load: function() {
		return callSummary().catch(function() { return null; });
	},

	render: function(sum) {
		var self = this;
		document.documentElement.classList.add('f50-simple');
		/* 共用的确认框与提示条样式（mud-dlg / mud-toast），与运行看板相同 */
		if (M.injectCss) M.injectCss();
		if (!document.getElementById('f50-simple-css')) {
			var st = document.createElement('style');
			st.id = 'f50-simple-css';
			st.textContent = CSS;
			document.head.appendChild(st);
		}
		this.installPwaTags();
		/* 没选过外观时默认跟随系统（白天浅色、夜间暗色） */
		try {
			if (!localStorage.getItem('f50.theme') && window.f50SetTheme) window.f50SetTheme('system');
		} catch (e) {}

		var root = document.createElement('div');
		root.className = 'fs';
		root.innerHTML =
			'<header class="fs-top"><div class="fs-brand"><b>F50 Pro</b><span data-k="sub"></span></div>' +
			'<div class="fs-topr">' + THEME_SEG + '<nav class="fs-mode" aria-label="显示模式"><a class="on" aria-current="page">简洁</a>' +
			'<a href="' + L.url('admin/dashboard') + '">高级</a></nav>' +
			'<a class="fs-out" href="' + L.url('admin/logout') + '" title="退出登录" aria-label="退出登录">' + ICON.out + '</a></div></header>' +
			'<main class="fs-grid">' +
			'<section class="fs-card fs-12 fs-hero" data-k="hero"></section>' +
			'<section class="fs-card fs-12" data-k="sims"></section>' +
			'<section class="fs-card fs-6" data-k="mode"></section>' +
			'<div class="fs-stack fs-6">' +
			'<section class="fs-card" data-k="devs"></section>' +
			'<section class="fs-card" data-k="svcs"></section>' +
			'</div>' +
			'<section class="fs-card fs-12" data-k="trend"></section>' +
			'</main>' +
			'<div class="fs-foot"><span class="fs-muted" data-k="stamp"></span>' +
			'<a href="' + L.url('admin/dashboard') + '">锁频、短信、APN、系统设置 → 高级模式</a></div>';
		this._root = root;
		this._busy = {};
		this._bal = {};
		this._balTimers = {};
		this._trendCard = null;
		this._trendData = null;
		this._check = null;
		this._cam = null;
		this._prevGoodCard = null;
		this._simRollbackCard = null;
		this._modeFallback = null;
		this._rate = null;
		this._prevRates = null;

		root.addEventListener('click', function(ev) {
			var b = ev.target.closest('[data-act]');
			if (!b || b.disabled) return;
			var act = b.getAttribute('data-act'), arg = b.getAttribute('data-arg');
			if (act === 'card') self.switchCard(Number(arg));
			else if (act === 'primary') self.setMode(arg, null);
			else if (act === 'auto') self.setMode(null, !b.classList.contains('on'));
			else if (act === 'revert-mode') self.revertMode();
			else if (act === 'svc') self.toggleService(arg, !b.classList.contains('on'));
			else if (act === 'probe') self.recheckCards();
			else if (act === 'check') self.runCheck();
			else if (act === 'camcheck') self.runCameraCheck();
			else if (act === 'wifi-list') self.manageWifiProfiles();
			else if (act === 'dev') self.editDevice(arg);
			else if (act === 'bal') self.queryBalance(Number(arg));
			else if (act === 'trend') self.selectTrendCard(Number(arg));
		});

		if (sum && sum.ok) this.paint(sum);
		else root.querySelector('[data-k="hero"]').innerHTML = '<div class="fs-muted">正在读取状态…</div>';
		setTimeout(function() { if (window.f50SyncThemeUI) window.f50SyncThemeUI(); }, 0);

		this._stopSummary = R.poll(function() { return callSummary(); }, function(s) {
			if (s && s.ok) self.paint(s);
		}, function() { return 5000; }, function() {
			var el = root.querySelector('[data-k="stamp"]');
			if (el) el.textContent = '暂时读不到设备状态，正在重试…';
		}, null, function() { return root.isConnected; });
		this._stopRates = R.poll(function() { return callRates(); }, function(r) {
			var d = R.rateDelta(self._prevRates, r);
			self._prevRates = r;
			if (d) { self._rate = d; self.paintSpeed(); }
		}, function() { return 2000; }, null, function() { self._prevRates = null; }, function() { return root.isConnected; });
		this._stopTrend = R.poll(function() {
			var cid = self._trendCard || (self._sum && self._sum.active && self._sum.active.card) || 0;
			return self.readTrend(cid);
		}, function() {}, function() { return 600000; }, null, null, function() { return root.isConnected; });
		return root;
	},

	unload: function() {
		if (this._stopSummary) this._stopSummary();
		if (this._stopRates) this._stopRates();
		if (this._stopTrend) this._stopTrend();
		var self = this;
		Object.keys(this._balTimers || {}).forEach(function(k) { clearTimeout(self._balTimers[k]); });
		document.documentElement.classList.remove('f50-simple');
	},

	installPwaTags: function() {
		var head = document.head;
		function add(tag, attrs) {
			var sel = tag + Object.keys(attrs).filter(function(k) { return k === 'rel' || k === 'name'; })
				.map(function(k) { return '[' + k + '="' + attrs[k] + '"]'; }).join('');
			if (head.querySelector(sel)) return;
			var el = document.createElement(tag);
			Object.keys(attrs).forEach(function(k) { el.setAttribute(k, attrs[k]); });
			head.appendChild(el);
		}
		add('link', { rel: 'manifest', href: '/luci-static/f50app/manifest.json' });
		add('link', { rel: 'apple-touch-icon', href: '/luci-static/f50app/icon-180.png' });
		add('meta', { name: 'apple-mobile-web-app-capable', content: 'yes' });
		add('meta', { name: 'mobile-web-app-capable', content: 'yes' });
		add('meta', { name: 'apple-mobile-web-app-title', content: 'F50 Pro' });
		add('meta', { name: 'apple-mobile-web-app-status-bar-style', content: 'default' });
	},

	q: function(k) { return this._root.querySelector('[data-k="' + k + '"]'); },

	paint: function(s) {
		if (this._sum && (s.uptime < this._sum.uptime || s.active?.card !== this._sum.active?.card ||
		    s.uplink?.mode !== this._sum.uplink?.mode || s.uplink?.kind !== this._sum.uplink?.kind ||
		    JSON.stringify(s.services) !== JSON.stringify(this._sum.services))) this._check = null;
		this.updateCamera(s.camera);
		this._sum = s;
		var t = s.temp || {};
		var sub = [];
		if (s.uptime != null) sub.push('已运行 ' + M.fmtUptime(s.uptime));
		if (t.board != null && t.chip != null) sub.push('机身 ' + Math.round(t.board) + '°C · 芯片 ' + Math.round(t.chip) + '°C');
		else if (t.board != null) sub.push('机身 ' + Math.round(t.board) + '°C');
		else if (t.chip != null || t.hottest != null) sub.push('芯片 ' + Math.round(t.chip != null ? t.chip : t.hottest) + '°C');
		this.q('sub').textContent = sub.join(' · ');
		this.paintHero(s);
		this.paintMode(s);
		this.paintSims(s);
		this.paintDevs(s);
		this.paintSvcs(s);
		this.paintTrend();
		var d = new Date(s.ts * 1000);
		this.q('stamp').textContent = '数据 ' + ('0' + d.getHours()).slice(-2) + ':' + ('0' + d.getMinutes()).slice(-2) + ':' +
			('0' + d.getSeconds()).slice(-2) + ' 更新 · 每 5 秒刷新';
	},

	activeCard: function(s) {
		var cards = s.cards || [];
		for (var i = 0; i < cards.length; i++) if (cards[i].active) return cards[i];
		return null;
	},

	paintHero: function(s) {
		var a = s.active || {}, up = s.uplink || {}, t = s.temp || {};
		var card = this.activeCard(s), u = (card && card.usage) || {};
		var wifi = up.kind === 'wifi';
		var online = wifi ? !!(up.wifi && up.wifi.connected) : (!!up.wan_up && up.kind !== 'none');
		var title = wifi ? 'Wi-Fi 中继' : (a.name || (card && card.name) || '未知');
		var net = wifi
			? '<span>' + esc(up.wifi.ssid || '上级 Wi-Fi') + (up.wifi.signal != null ? ' · ' + wifiLabel(up.wifi.signal) : '') + '</span>'
			: (a.registered
				? bars(a.bars || 0) + '<span>' + esc((a.network ? a.network.replace('中国', '') + '网络' : '') + (a.rat ? ' · ' + a.rat : '') +
					(a.quality && a.quality !== '未知' ? ' · 信号' + a.quality : '')) + '</span>'
				: '<span>正在搜索网络…</span>');
		if (a.roaming) net += '<span class="fs-chip warn">漫游中 · 注意费用</span>';
		var tLabel = t.alert_src === 'board' ? '机身 ' : '芯片 ';
		var tVal = t.alert_temp != null ? t.alert_temp : t.hottest;
		if (t.level === 'warm' && tVal != null) net += '<span class="fs-chip warn">' + tLabel + Math.round(tVal) + '°C · 偏热</span>';
		else if (t.level === 'hot' && tVal != null) net += '<span class="fs-chip bad">' + tLabel + Math.round(tVal) + '°C · 过热</span>';
		if (u.quota_blocked) net += '<span class="fs-chip bad">流量卡已触发限额</span>';
		else if (u.over_limit || u.daily_over_limit) net += '<span class="fs-chip warn">' + (u.over_limit && u.daily_over_limit ? '今日和本期' : u.daily_over_limit ? '今日' : '本期') + '用量已达限额 · 仅提醒</span>';

		var usage;
		if (wifi) {
			usage = '<div><div class="fs-mrow"><span class="fs-muted">走 Wi-Fi 中继，不消耗流量卡</span></div>' +
				'<div class="fs-muted">' + (card ? esc(card.name) + ' 今日已用 ' + bytes(u.today_used) : '') + '</div></div>';
		} else if (u.has_plan) {
			var pd = pct(u.today_used, u.daily_limit), pm = pct(u.cycle_used, u.monthly_limit);
			usage =
				(u.daily_limit > 0
					? '<div><div class="fs-mrow"><span class="fs-muted">今日已用</span><b>' + bytes(u.today_used) + ' <span>/ 每天 ' + gb(u.daily_limit) + '</span></b></div>' +
						'<div class="fs-meter"><i class="' + meterCls(pd) + '" style="width:' + pd + '%"></i></div></div>'
					: '<div><div class="fs-mrow"><span class="fs-muted">今日已用</span><b>' + bytes(u.today_used) + '</b></div></div>') +
				'<div><div class="fs-mrow"><span class="fs-muted">本期已用' + (u.cycle_end ? ' · ' + resetLabel(u.cycle_end) : '') + '</span>' +
				'<b>' + bytes(u.cycle_used) + ' <span>/ ' + gb(u.monthly_limit) + '</span></b></div>' +
				'<div class="fs-meter"><i class="' + meterCls(pm) + '" style="width:' + pm + '%"></i></div></div>';
		} else {
			usage = '<div><div class="fs-mrow"><span class="fs-muted">今日已用</span><b>' + bytes(u.today_used) + '</b></div></div>' +
				'<div><div class="fs-mrow"><span class="fs-muted">本期已用</span><b>' + bytes(u.cycle_used) + '</b></div>' +
				'<div class="fs-muted">套餐未设置 · <a href="' + L.url('admin/modem/traffic') + '">去设置</a></div></div>';
		}

		this.q('hero').innerHTML =
			'<div><div class="fs-who' + (online ? '' : ' down') + '"><span class="fs-dot"></span>' + (online ? '正在上网' : '没有联网') +
				(!wifi && (a.position || (card && card.position)) ? '<span class="fs-pos">' + esc(a.position || card.position) + '</span>' : '') + '</div>' +
			'<div class="fs-carrier">' + esc(title) + '</div>' +
			'<div class="fs-net">' + net + '</div>' +
			'<div class="fs-speed"><div><span class="fs-muted">下载</span><b data-k="dl">—<em>Mbps</em></b></div>' +
			'<div><span class="fs-muted">上传</span><b data-k="ul">—<em>Mbps</em></b></div></div></div>' +
			'<div class="fs-usage">' + usage + '</div>';
		this.paintSpeed();
	},

	paintSpeed: function() {
		var dl = this.q('dl'), ul = this.q('ul');
		if (!dl || !this._rate) return;
		dl.innerHTML = mbps(this._rate.dl) + '<em>Mbps</em>';
		ul.innerHTML = mbps(this._rate.ul) + '<em>Mbps</em>';
	},

	updateCamera: function(next) {
		var deadline = this._cameraDeadline;
		function apply(job) {
			if (!job || job.done) return job;
			// Ignore stale summaries and never attach another user's later run.
			if (job.id && next && next.id === job.id) job = next;
			if (!job.done && Date.now() >= deadline) {
				['first', 'second'].forEach(function(k) {
					if (!job[k] || job[k].reason === 'pending')
						job[k] = { ok: false, reason: 'timeout', text: '连接超时' };
				});
				job.done = true;
			}
			return job;
		}
		if (this._cam && !this._cam.done) this._cam = apply(this._cam);
		if (this._check && this._check.camera && !this._check.camera.done) this._check.camera = apply(this._check.camera);
	},

	paintMode: function(s) {
		var checking = !!this._busy.check;
		var camBusy = !!(this._busy.cam || (this._cam && !this._cam.done) || (this._check && this._check.camera && !this._check.camera.done));
		var up = s.uplink || {}, m = modeOf(up.mode), busy = !!this._busy.mode;
		var hasWifi = !!(up.wifi && up.wifi.ssid);
		var savedCount = (up.wifi && up.wifi.saved_count != null) ? up.wifi.saved_count : (hasWifi ? 1 : 0);
		var savedMax = (up.wifi && up.wifi.saved_max) || 32;
		var wifiNote = (up.wifi && up.wifi.note) ? '（' + up.wifi.note + '）' : '';
		var fb = this._modeFallback;
		var fbHtml = fb ? '<div class="fs-note">' + esc(fb.msg) +
			(fb.mode ? ' <button type="button" class="fs-btn" data-act="revert-mode"' + (busy ? ' disabled' : '') + '>切回上一模式</button>' : '') + '</div>' : '';
		this.q('mode').innerHTML =
			'<h2>上网方式' + (busy ? ' <small>正在切换…</small>' : (up.mode ? ' <small>' + esc(modeName(up.mode)) + '</small>' : '')) + '</h2>' +
			'<div class="fs-seg" role="group" aria-label="主用线路">' +
			'<button type="button" data-act="primary" data-arg="cell" class="' + (m.primary === 'cell' ? 'on' : '') + '"' + (busy ? ' disabled' : '') + '>流量卡<small>用 SIM 卡上网</small></button>' +
			'<button type="button" data-act="primary" data-arg="wifi" class="' + (m.primary === 'wifi' ? 'on' : '') + '"' + (busy ? ' disabled' : '') + '>Wi-Fi 中继<small>' +
				(hasWifi ? esc(up.wifi.ssid) : '连酒店 / 家里 Wi-Fi') + '</small></button></div>' +
			fbHtml +
			'<div class="fs-row"><div class="t"><b>常用中继 Wi-Fi <span class="fs-tag">已存 ' + esc(savedCount) + ' / ' + esc(savedMax) + '</span></b><span class="fs-muted">' +
				(hasWifi ? ('当前槽位：' + esc(up.wifi.ssid + wifiNote) + ' · 按三下切 Wi-Fi 时自动匹配现场信号') : '可存家里、咖啡馆、酒店等多个 Wi-Fi，按三下自动识网连接') + '</span></div>' +
				'<button type="button" class="fs-btn" data-act="wifi-list"' + (busy ? ' disabled' : '') + '>管理列表</button></div>' +
			'<div class="fs-row"><div class="t"><b>断线自动切到另一条</b><span class="fs-muted">' +
				(m.primary === 'cell' ? '流量卡断了改用 Wi-Fi，恢复后切回' : 'Wi-Fi 断了改用流量卡，恢复后切回') + '</span></div>' +
				'<button type="button" class="fs-sw' + (m.auto ? ' on' : '') + '" data-act="auto" aria-label="断线自动切换"' + (busy ? ' disabled' : '') + '></button></div>' +
			'<div class="fs-row"><div class="t"><b>网络体检</b><span class="fs-muted">低流量检查当前出口、公网 HTTPS、代理和回家服务</span></div>' +
				'<button type="button" class="fs-btn" data-act="check"' + ((checking || (this._check && this._check.camera && !this._check.camera.done)) ? ' disabled' : '') + '>' + ((checking || (this._check && this._check.camera && !this._check.camera.done)) ? '检测中…' : '开始') + '</button></div>' +
			(this._check ? this.checkHtml(this._check) : '') +
			'<div class="fs-row"><div class="t"><b>摄像头体检</b><span class="fs-muted">按需拉取两路视频首帧（经 VPS，最多约 3 MB）</span></div>' +
				'<button type="button" class="fs-btn" data-act="camcheck"' + (camBusy ? ' disabled' : '') + '>' + (camBusy ? '检测中…' : '检测') + '</button></div>' +
			(this._cam ? this.camHtml(this._cam) : '');
	},

	checkHtml: function(c) {
		if (!c.ok) return '<div class="fs-note">体检没有完成，请稍后再试。</div>';
		var p = c.ping || {}, ch = c.channels || {}, h = ch.home || {}, d = ch.direct || null, camera = c.camera || null;
		var u = c.uplink || (this._sum && this._sum.uplink) || {};
		var uplinkLabel = u.label || (u.kind === 'wifi' ? ('Wi-Fi 中继' + (u.wifi && u.wifi.ssid ? '（' + u.wifi.ssid + '）' : '')) : u.kind === 'cell' ? '流量卡' : u.kind === 'none' ? '无默认出口' : '未验证');
		var dt = new Date((c.ts || 0) * 1000);
		var stamp = c.ts ? ('0'+dt.getHours()).slice(-2) + ':' + ('0'+dt.getMinutes()).slice(-2) : '';

		function okTxt(x, okLabel, badLabel) { return x ? (x.ok ? okLabel : badLabel) : '—'; }
		var directTxt = d ? (d.ok ? '通' : '不通' + (d.http_code && d.http_code !== '000' ? ' (' + esc(d.http_code) + ')' : '')) : '未验证';
		var advice = p.advice || '';
		if (d && !d.ok) {
			advice = '异常：公网 HTTPS 失败（HTTP ' + (d.http_code || '000') + '），不建议视频会议';
		}
		var camRows = camera
			? '<div class="fs-home"><span class="fs-muted">摄像头 A</span><b>' + cameraText(camera.first) + '</b></div>' +
			  '<div class="fs-home"><span class="fs-muted">摄像头 B</span><b>' + cameraText(camera.second) + '</b></div>'
			: '';
		return '<div class="fs-note">上次体检 ' + stamp + ' · 从 F50 检测，终端权限另计</div><div class="fs-check">' +
			'<div class="fs-home"><span class="fs-muted">实际出口</span><b>' + esc(uplinkLabel) + '</b></div>' +
			'<div><span class="fs-muted">公网直连</span><b>' + directTxt + '</b></div>' +
			'<div><span class="fs-muted">延迟 / 抖动</span><b>' + (p.avg_ms != null ? p.avg_ms + ' / ' + p.jitter_ms + ' ms' : '—') + '</b></div>' +
			'<div><span class="fs-muted">丢包</span><b>' + (p.loss_pct != null ? p.loss_pct + '%' : '—') + '</b></div>' +
			'<div><span class="fs-muted">代理</span><b>' + (ch.proxy && ch.proxy.running ? okTxt(ch.proxy, '通', '不通') : '未开') + '</b></div>' +
			'<div><span class="fs-muted">回家通道</span><b>' + diagnosticText(h.channel) + '</b></div>' +
			'<div class="fs-home"><span class="fs-muted">家庭服务</span><b>' + diagnosticText(h.services) + '</b></div>' +
			camRows + '</div>' +
			(advice ? '<div class="fs-note">' + esc(advice) + '</div>' : '');
	},

	camHtml: function(camera) {
		var dt = new Date((camera.ts || 0) * 1000);
		var stamp = camera.ts ? ('0'+dt.getHours()).slice(-2) + ':' + ('0'+dt.getMinutes()).slice(-2) : '';
		return '<div class="fs-note">摄像头检测 ' + (stamp ? stamp + ' ' : '') + '· 经 VPS 按需拉流</div><div class="fs-check">' +
			'<div class="fs-home"><span class="fs-muted">摄像头 A</span><b>' + cameraText(camera.first) + '</b></div>' +
			'<div class="fs-home"><span class="fs-muted">摄像头 B</span><b>' + cameraText(camera.second) + '</b></div></div>';
	},

	paintSims: function(s) {
		var self = this, busyCard = this._busy.card;
		var anyBusy = !!this._busy.probe || !!busyCard || (s.busy && (s.busy.switching || s.busy.probe));
		var byId = {};
		(s.cards || []).forEach(function(c) { byId[c.card] = c; });
		var filled = (s.cards || []).filter(function(c) { return !c.empty; }).length;
		function cardHtml(id) {
			var c = byId[id], u = c.usage || {}, st = '', ac = '', tag, cls = 'fs-sim';
			if (c.empty) {
				return '<div class="fs-sim empty"><div class="hd"><span class="nm">' + esc(c.position) + '</span><span class="fs-tag">空卡位</span></div>' +
					'<div class="fs-muted">没有插卡</div></div>';
			}
			if (c.active) {
				cls += ' active';
				var registered = !!(s.active && s.active.registered);
				var dialled = registered && !!(s.uplink && s.uplink.wan_up);
				var selected = !registered ? '已选 · 未注册' : !dialled ? '已选 · 未拨通' :
					s.uplink.kind === 'wifi' ? '蜂窝待机' : s.uplink.kind === 'cell' ? '使用中' : '已选中';
				tag = '<span class="fs-tag' + (dialled && s.uplink.kind === 'cell' ? ' on' : '') + '">' + selected + '</span>';
				st = u.has_plan
					? '<span class="fs-nw">本期 <b>' + bytes(u.cycle_used) + '</b> / ' + gb(u.monthly_limit) + '</span><br>今日 <b>' + bytes(u.today_used) + '</b>'
					: '今日 <b>' + bytes(u.today_used) + '</b><br>' + (c.pool_shared ? '<span class="fs-tag pool">内置共用池</span> ' : '') + '套餐未设置';
			} else {
				tag = '<span class="fs-tag">' + (c.last_probe === 'searching' ? '上次搜网中' : c.mounted ? '已接入' : '未接入') + '</span>';
				st = u.has_plan
					? (u.live ? '<span class="fs-nw">本期 <b>' + bytes(u.cycle_used) + '</b> / ' + gb(u.monthly_limit) + '</span>' : '套餐 ' + gb(u.monthly_limit) + ' / 月')
					: (c.pool_shared ? '<span class="fs-tag pool">内置共用池</span> ' : '') + '套餐未设置';
				if (c.vowifi_protected) ac = '<span class="fs-muted">VoWiFi 专用</span>';
				else if (c.valid === true) ac = '<button type="button" class="fs-btn" data-act="card" data-arg="' + c.card + '"' + (anyBusy ? ' disabled' : '') + '>' +
					(busyCard === c.card ? '切换中…' : '切到这张') + '</button>';
				else {
					ac = '<span class="fs-muted">' + esc(SIM_STATUS[c.status] || '待检测') + '</span> ' +
						'<button type="button" class="fs-btn" data-act="probe"' + (anyBusy ? ' disabled' : '') + '>重新检测</button>';
					if (c.valid === false) cls += ' off';
				}
			}
			var kind = esc(c.position) + (c.operator ? ' · ' + esc(c.operator.replace('中国', '')) + '网络' : '');
			var balHtml = '';
			if (c.mounted && c.valid === true) {
				var bs = self._bal[c.card];
				var bcache = c.balance;
				var btxt = bcache && bcache.amount != null
					? '余额 <b>¥' + Number(bcache.amount).toFixed(2) + '</b>' + (bcache.at ? ' · ' + agoLabel(bcache.at) : '')
					: '';
				var btn = c.balance_code
					? '<button type="button" class="fs-link-btn" data-act="bal" data-arg="' + c.card + '"' + (bs && bs.waiting ? ' disabled' : '') + '>' + (bs && bs.waiting ? '查询中…' : '查余额') + '</button>'
					: '';
				if (btxt || btn) balHtml += '<div class="fs-bal">' + btxt + btn + '</div>';
				if (bs && bs.msg) balHtml += '<div class="fs-bal-msg">' + esc(bs.msg) + '</div>';
			}
			return '<div class="' + cls + '"><div class="hd"><span class="nm">' + esc(c.name) + '</span>' + tag + '</div>' +
				'<div class="fs-muted">' + kind + '</div><div class="st">' + st + '</div>' + balHtml + (ac ? '<div class="ac">' + ac + '</div>' : '') + '</div>';
		}
		var defaultCh = { 1: 1, 4: 1, 2: 2, 3: 2 };
		var groups = { 1: [], 2: [] }, other = [];
		(s.cards || []).forEach(function(c) {
			var ch = c.channel === 1 || c.channel === 2 ? c.channel : defaultCh[c.card];
			if (ch === 1 || ch === 2) groups[ch].push(c.card);
			else other.push(c.card);
		});
		function sortPair(ids) {
			return ids.sort(function(a, b) {
				var ea = byId[a].external ? 1 : 0, eb = byId[b].external ? 1 : 0;
				return ea !== eb ? ea - eb : a - b;
			});
		}
		var html = '';
		[1, 2].forEach(function(ch) {
			var ids = sortPair(groups[ch]);
			if (!ids.length) return;
			html += '<div class="fs-ch"><div class="fs-ch-hd"><span>通道 ' + ch + '</span><small>二选一</small></div>' +
				'<div class="fs-ch-row' + (ids.length === 1 ? ' single' : '') + '">' +
				ids.map(cardHtml).join('<span class="fs-xor" aria-hidden="true">⇄</span>') + '</div></div>';
		});
		if (other.length) {
			html += '<div class="fs-ch"><div class="fs-ch-hd"><span>其他</span></div>' +
				'<div class="fs-ch-row single">' + other.map(cardHtml).join('') + '</div></div>';
		}
		var rbCard = this._simRollbackCard && byId[this._simRollbackCard];
		var rbBtn = (rbCard && !rbCard.active && rbCard.valid === true)
			? ' <button type="button" class="fs-btn" data-act="card" data-arg="' + rbCard.card + '"' + (anyBusy ? ' disabled' : '') + '>返回上一张卡（' + esc(rbCard.name) + '）</button>' : '';
		this.q('sims').innerHTML = '<h2>上网卡 <small>已插 ' + filled + ' 张 · 一次用一张，切换会短暂断网</small></h2>' +
			'<div class="fs-sims">' + html + '</div>' +
			((this._simMsg || rbBtn) ? '<div class="fs-note">' + esc(this._simMsg || '') + rbBtn + '</div>' : '');
	},

	paintDevs: function(s) {
		var box = this.q('devs');
		var oldWrap = box && box.querySelector ? box.querySelector('.fs-devs') : null;
		var prevScroll = oldWrap ? oldWrap.scrollTop : 0;
		var raw = (s.clients || []).filter(function(c) { return c.active; });
		function rank(c) { return c.owner === 'me' ? 0 : 1; }
		var list = raw.map(function(c, i) { return { c: c, i: i }; })
			.sort(function(a, b) {
				var d = rank(a.c) - rank(b.c);
				return d !== 0 ? d : a.i - b.i;
			})
			.map(function(x) { return x.c; });
		var ap = s.wifi_ap || {};
		var html = list.length ? '<div class="fs-devs' + (list.length > 2 ? ' more' : '') + '">' + list.map(function(c) {
			var meta = c.via === 'wifi'
				? 'Wi-Fi' + (c.signal != null ? ' · ' + wifiLabel(c.signal) : '') + (c.rate ? ' · ' + esc(String(c.rate).replace(/\\/g, '').replace('Mbit/s', 'Mbps')) : '')
				: (c.via === 'usb' ? 'USB 网线' : '连接方式未知');
			var otag = c.owner === 'me' ? '<span class="fs-tag me">已信任</span>'
				: '<span class="fs-tag guest">访客</span>';
			return '<div class="fs-dev" data-act="dev" data-arg="' + esc(c.mac || '') + '" title="点击修改名称和访问权限">' +
				'<span class="fs-ico">' + devIcon(c) + '</span><div class="t"><b>' + esc(c.name) + '</b>' +
				'<span class="fs-muted">' + meta + (c.ip ? ' · ' + esc(c.ip) : '') + '</span></div>' +
				(s.policy_pending ? '<span class="fs-tag">权限待核实</span>' : otag) + '</div>';
		}).join('') + '</div>' : '<div class="fs-muted">现在没有设备连接</div>';
		box.innerHTML = '<h2>已连接 ' + list.length + ' 台 <small>Wi-Fi「' + esc(ap.ssid || '') + '」' +
			(ap.band ? ' · ' + (ap.band === '5g' ? '5 GHz' : '2.4 GHz') : '') + '</small></h2>' + html;
		var wrap = box && box.querySelector ? box.querySelector('.fs-devs') : null;
		if (wrap) {
			if (prevScroll > 0) wrap.scrollTop = prevScroll;
			var syncEnd = function() {
				wrap.classList.toggle('at-end', wrap.scrollTop + wrap.clientHeight >= wrap.scrollHeight - 4);
			};
			syncEnd();
			wrap.addEventListener('scroll', syncEnd, { passive: true });
		}
	},

	editDevice: function(mac) {
		var self = this, s = this._sum;
		if (!mac || !s) return;
		var dev = null;
		(s.clients || []).forEach(function(c) { if (c.mac === mac) dev = c; });
		if (!dev) return;
		var isUsb = dev.via === 'usb';
		var wasTrusted = isUsb || dev.owner === 'me';
		var box = document.createElement('div');
		box.className = 'fs-edit';
		box.innerHTML =
			'<label>显示名称<input type="text" maxlength="32" value="' + esc(dev.name || '') + '" placeholder="留空则恢复默认名称"></label>' +
			'<label>访问权限<div class="fs-edit-own">' +
			'<button type="button" data-own="me" class="' + (wasTrusted ? 'on' : '') + '">已信任（自用 / 家人）</button>' +
			'<button type="button" data-own="guest" class="' + (!wasTrusted ? 'on' : '') + '"' + (isUsb ? ' disabled title="USB 有线维护设备固定为已信任"' : '') + '>访客（默认隔离）</button>' +
			'</div><div class="fs-muted" style="margin-top:6px;line-height:1.45">' +
			(isUsb ? 'USB 有线维护设备固定为「已信任」，不可降为访客。' : '新连入 Wi-Fi 的设备默认均为「访客」（仅可上公网，禁止访问管理后台、家庭服务、局域网其它设备及 OpenClash）。自用或家人手机建议先把该 Wi-Fi 的私有无线地址设为「固定」，再设为「已信任」。') +
			'</div></label>';
		var input = box.querySelector('input');
		// Renaming must not persist a transient USB exemption or stale role.
		var ownerVal = 'keep';
		box.querySelector('.fs-edit-own').addEventListener('click', function(ev) {
			var b = ev.target.closest('[data-own]');
			if (!b || b.disabled) return;
			var selected = b.getAttribute('data-own');
			ownerVal = (selected === 'me') === wasTrusted ? 'keep' : selected;
			box.querySelectorAll('[data-own]').forEach(function(el) { el.classList.toggle('on', el === b); });
		});
		M.confirmBox('编辑设备 · ' + (dev.ip || dev.id || mac), '', { content: box, okText: '保存' }).then(function(ok) {
			if (!ok) return;
			var name = (input.value || '').trim();
			var save = function() {
				return callDeviceSet(mac, name, ownerVal).then(function(r) {
					if (r && r.ok) {
						M.toast(r.verified ? '权限已回读确认' : '设备信息已保存', { type: 'success' });
						self.refreshSoon([200]);
					} else {
						var err = (r && r.error) || '未知原因';
						if (err === 'policy_pending') {
							M.toast('档案已保存，权限尚未确认生效。请再次保存以重试，期间不要依赖访客隔离。', { type: 'warn' });
							self.refreshSoon([200]);
							return;
						}
						if (err === 'device_busy') err = '其他设备正在保存，请刷新后重试';
						if (err === 'profiles_unavailable') err = '设备档案无法读取';
						if (err === 'usb_cannot_be_guest') err = 'USB 有线维护设备固定为已信任';
						M.toast('保存失败：' + err, { type: 'error' });
					}
				}).catch(function() {
					M.toast('请求中断，权限结果未知。请刷新核实后再操作。', { type: 'warn' });
				});
			};
			if (ownerVal === 'guest' && wasTrusted) {
				return M.confirmBox('移出「已信任」并恢复访客隔离？',
					'确认生效后该设备将只能访问公网。若正在这台无线设备上操作，需改用其它已信任设备或 USB 核实结果。',
					{ okText: '确认移出', danger: true }).then(function(yes) {
					if (yes) return save();
				});
			}
			return save();
		});
	},

	queryBalance: function(cid) {
		var self = this, s = this._sum;
		if (!s || (this._bal[cid] && this._bal[cid].waiting)) return;
		var card = null;
		(s.cards || []).forEach(function(c) { if (c.card === cid) card = c; });
		if (!card || !card.balance_code) return;
		var code = card.balance_code;
		M.confirmBox('查询「' + card.name + '」余额？',
			'会用这张卡给 ' + code.num + ' 发一条短信「' + code.text + '」，运营商可能收取约 0.1 元。物联网卡可能不支持短信查询。',
			{ okText: '发送查询' }).then(function(ok) {
			if (!ok) return;
			self._bal[cid] = { waiting: true, msg: '正在发送查询短信…' };
			self.paintSims(self._sum);
			return callBalanceQuery(cid).then(function(r) {
				if (!r || !r.ok) {
					self._bal[cid] = { waiting: false, msg: '发送失败：' + ((r && r.error) || '未知原因') };
					self.paintSims(self._sum);
					return;
				}
				self._bal[cid] = { waiting: true, msg: '等待运营商回复…' };
				self.paintSims(self._sum);
				self.pollBalance(cid, Date.now() + 150000);
			}).catch(function() {
				self._bal[cid] = { waiting: false, msg: '发送请求失败，请稍后重试' };
				self.paintSims(self._sum);
			});
		});
	},

	pollBalance: function(cid, deadline) {
		var self = this;
		if (!self._root || !self._root.isConnected) return;
		clearTimeout(self._balTimers[cid]);
		self._balTimers[cid] = setTimeout(function() {
			if (!self._root || !self._root.isConnected) return;
			callBalanceGet(cid).then(function(r) {
				if (!r || !r.ok) throw new Error('bad');
				if (r.status === 'ok') {
					self._bal[cid] = { waiting: false, msg: '已更新：¥' + Number(r.amount).toFixed(2) };
					M.toast('余额已更新：¥' + Number(r.amount).toFixed(2), { type: 'success' });
					self.refreshSoon([200]);
				} else if (r.status === 'send_failed') {
					var errMsg = '短信发送失败' + (r.error ? '（' + r.error + '）' : '') + '：此卡可能不支持短信或射频未开启';
					self._bal[cid] = { waiting: false, msg: errMsg };
					M.toast(errMsg, { type: 'error' });
					self.paintSims(self._sum);
				} else if (r.status === 'no_reply') {
					self._bal[cid] = { waiting: false, msg: '没有收到回复（这张卡可能不支持短信查询）' };
					self.paintSims(self._sum);
				} else if (r.status === 'unparsed') {
					self._bal[cid] = { waiting: false, msg: '收到回复但没识别出金额：' + (r.text || '') };
					self.paintSims(self._sum);
				} else if (r.status === 'waiting' && Date.now() < deadline) {
					self._bal[cid] = { waiting: true, msg: '等待运营商回复…' };
					self.pollBalance(cid, deadline);
				} else {
					self._bal[cid] = { waiting: false, msg: '没有收到回复（这张卡可能不支持短信查询）' };
					self.paintSims(self._sum);
				}
			}).catch(function() {
				if (Date.now() < deadline) self.pollBalance(cid, deadline);
				else {
					self._bal[cid] = { waiting: false, msg: '查询状态读取超时' };
					self.paintSims(self._sum);
				}
			});
		}, 5000);
	},

	selectTrendCard: function(cid) {
		if (!cid || (cid === this._trendCard && this._trendData && this._trendData.ok)) return;
		this._trendCard = cid;
		this._trendData = null;
		this.paintTrend();
		return this.readTrend(cid);
	},

	readTrend: function(cid) {
		var self = this, request = {};
		this._trendRequest = request;
		return callHistory(cid).catch(function() { return null; }).then(function(h) {
			if (self._trendRequest !== request) return;
			var card = cid || (h && h.card) || self._trendCard;
			if (!card || (self._trendCard && self._trendCard !== card)) return;
			self._trendCard = card;
			self._trendData = h && h.card === card ? h : { ok: 0, card: card, error: 'read_failed' };
			self.paintTrend();
			return self._trendData;
		});
	},

	paintTrend: function() {
		var el = this.q('trend'), s = this._sum;
		if (!el || !s) return;
		var byId = {};
		(s.cards || []).forEach(function(c) { byId[c.card] = c; });
		var tabs = [1, 2, 4, 3].filter(function(id) { return byId[id] && !byId[id].empty; }).map(function(id) { return byId[id]; });
		if (!this._trendCard && s.active && s.active.card) this._trendCard = s.active.card;
		var seg = tabs.length ? '<div class="fs-tseg" role="group" aria-label="选择卡位">' + tabs.map(function(c) {
			return '<button type="button" data-act="trend" data-arg="' + c.card + '" class="' + (c.card === this._trendCard ? 'on' : '') + '">' + esc(c.name) + '</button>';
		}, this).join('') + '</div>' : '';

		var h = this._trendData;
		if (!h || h.card !== this._trendCard) {
			el.innerHTML = '<div class="fs-trend-hd"><h2>用量趋势 · 近 30 天</h2>' + seg + '</div><div class="fs-muted">正在加载用量记录…</div>';
			return;
		}
		var today = s.day_key || h.day_key;
		var now = Date.parse(today + 'T00:00:00Z');
		if (!h.ok || !Array.isArray(h.days) || !isFinite(now) ||
		    (byId[h.card] && byId[h.card].pool && h.pool !== byId[h.card].pool)) {
			el.innerHTML = '<div class="fs-trend-hd"><h2>用量趋势 · 近 30 天</h2>' + seg + '</div>' +
				'<div class="fs-note">读取历史流量账本失败，用量未知。可点击卡名重试。</div>';
			return;
		}
		var map = {};
		h.days.forEach(function(d) { if (d && Number.isFinite(d.total) && d.total >= 0) map[d.date] = d.total; });
		var barsArr = [];
		var sum = 0, maxV = 0, maxDate = '', known = 0;
		for (var i = 29; i >= 0; i--) {
			var dt = new Date(now - i * 86400000);
			var k = dt.toISOString().slice(0, 10), v = map[k];
			barsArr.push({ date: k, total: v, today: i === 0, md: (dt.getUTCMonth() + 1) + '/' + dt.getUTCDate() });
			if (v == null) continue;
			known++;
			sum += v;
			if (v > maxV) { maxV = v; maxDate = (dt.getUTCMonth() + 1) + ' 月 ' + dt.getUTCDate() + ' 日'; }
		}
		var dailyCap = h.daily_limit > 0 ? h.daily_limit : 0;
		var scaleMax = Math.max(maxV, dailyCap > 0 && maxV > dailyCap * 0.25 ? dailyCap * 1.08 : 0, 1);
		var W = 900, H = 152, padT = 12, padB = 2, padL = 4, padR = 4;
		var plotH = H - padT - padB, plotW = W - padL - padR;
		var step = plotW / 30, bw = Math.max(6, step * 0.62);
		var svg = '<svg class="fs-chart" viewBox="0 0 ' + W + ' ' + H + '" preserveAspectRatio="none" role="img" aria-label="近 30 天流量柱状图">';
		svg += '<line class="grid" x1="' + padL + '" y1="' + (padT + plotH) + '" x2="' + (W - padR) + '" y2="' + (padT + plotH) + '"/>';
		if (dailyCap > 0 && dailyCap <= scaleMax) {
			var cy = padT + plotH - (dailyCap / scaleMax) * plotH;
			svg += '<line class="cap" x1="' + padL + '" y1="' + cy.toFixed(1) + '" x2="' + (W - padR) + '" y2="' + cy.toFixed(1) + '"><title>日上限 ' + esc(gb(dailyCap)) + '</title></line>';
		}
		barsArr.forEach(function(b, idx) {
			if (b.total == null) return;
			var x = padL + idx * step + (step - bw) / 2;
			var bh = b.total > 0 ? Math.max(4, (b.total / scaleMax) * plotH) : 2;
			var y = padT + plotH - bh;
			var cls = b.total <= 0 ? 'bar zero' : (b.today ? 'bar today' : 'bar');
			svg += '<rect class="' + cls + '" x="' + x.toFixed(1) + '" y="' + y.toFixed(1) + '" width="' + bw.toFixed(1) + '" height="' + bh.toFixed(1) + '" rx="3"><title>' + esc(b.date + ' ' + bytes(b.total)) + '</title></rect>';
		});
		svg += '</svg>';
		svg += '<div class="fs-chart-x"><span>' + esc(barsArr[0].md) + '</span><span>' + esc(barsArr[14].md) + '</span><span>今天</span></div>';

		var stat = known ? (known < 30 ? '有记录的 ' + known + ' 天（其余未知） · ' : '') +
			'合计 <b>' + bytes(sum) + '</b> · 日均 <b>' + bytes(sum / known) + '</b>' +
			(maxV > 0 ? ' · 最多 <b>' + bytes(maxV) + '</b>（' + maxDate + '）' : '') +
			(dailyCap > 0 && maxV <= dailyCap * 0.25 ? ' · 日上限 ' + gb(dailyCap) : '') : '近 30 天无可用记录，用量未知。';
		if (!known) svg = '';
		var mlist = (h.months || []).slice(-6).reverse();
		var mHtml = mlist.length ? '<div class="fs-months">' + mlist.map(function(m) {
			return '<div><span>' + esc(m.date) + '</span><b>' + (Number.isFinite(m.total) && m.total >= 0 ? bytes(m.total) : '未知') + '</b></div>';
		}).join('') + '</div>' : '';

		el.innerHTML = '<div class="fs-trend-hd"><h2>用量趋势 · 近 30 天</h2>' + seg + '</div>' + svg +
			'<div class="fs-trend-stat">' + stat + '</div>' + mHtml;
	},

	paintSvcs: function(s) {
		var sv = s.services || {}, b = this._busy;
		var ts = !!(sv.tailscale && sv.tailscale.running);
		var oc = !!(sv.openclash && (sv.openclash.running || sv.openclash.enabled));
		function row(icon, name, desc, key, on) {
			return '<div class="fs-svc"><span class="fs-ico">' + icon + '</span><div class="t"><b>' + name + '</b><span class="fs-muted">' + desc + '</span></div>' +
				'<button type="button" class="fs-sw' + (on ? ' on' : '') + '" data-act="svc" data-arg="' + key + '" aria-label="' + name + '"' + (b['svc_' + key] ? ' disabled' : '') + '></button></div>';
		}
		this.q('svcs').innerHTML = '<h2>附加功能 <small>关掉不影响普通上网</small></h2>' +
			row(ICON.home, '回家', b.svc_tailscale ? '正在切换…' : (ts ? 'Tailscale 运行中 · 用体检检查家庭服务' : 'Tailscale 已关闭'), 'tailscale', ts) +
			row(ICON.globe, '代理', b.svc_openclash ? '正在切换…' : (sv.openclash && sv.openclash.running ? 'OpenClash 运行中 · 用体检检查代理' : oc ? '已启用，进程未运行' : 'OpenClash 已关闭'), 'openclash', oc);
	},

	refreshSoon: function(delays) {
		var self = this;
		(delays || [1500]).forEach(function(ms) {
			setTimeout(function() {
				if (!self._root || !self._root.isConnected) return;
				callSummary().then(function(s) { if (s && s.ok) self.paint(s); }).catch(function() {});
			}, ms);
		});
	},

	manageWifiProfiles: function() {
		var self = this;
		var box = document.createElement('div');
		box.className = 'fs-wlist';
		box.innerHTML = '<div class="fs-muted">正在读取常用中继 Wi-Fi 列表…</div>';
		var state = { data: null, scanning: false, busy: false, form: null };

		function errText(code) {
			var map = {
				invalid_ssid: 'Wi-Fi 名称长度需为 1~32 字节且不含控制字符',
				invalid_encryption: '不支持的加密方式',
				invalid_key: '密码长度需为 8~63 位',
				key_required: '请填写 Wi-Fi 密码（至少 8 位）',
				slots_full: '32 个记忆槽位已全部置顶，请先取消某个置顶或删除旧项',
				active_in_wifi_only: '当前正处于「仅 Wi-Fi 中继」且正在使用此 Wi-Fi，请先切回流量卡再删除',
				wifi_profiles_busy: '另一个保存操作正在进行，请稍后重试',
				not_found: '未找到该条 Wi-Fi 记忆'
			};
			return map[code] || code || '操作失败';
		}

		function render() {
			var d = state.data;
			if (!d || !d.ok) {
				box.innerHTML = '<div class="fs-note">读取常用中继 Wi-Fi 列表失败，请刷新重试。</div>';
				return;
			}
			var profs = d.profiles || [];
			var nearby = d.nearby || [];
			var html = '<div class="fs-wbar">' +
				'<span class="fs-muted">已存 <b>' + esc(profs.length) + ' / ' + esc(d.max || 32) + '</b> 个（密码仅存于设备，按三下切 Wi-Fi 时自动选最佳信号）</span>' +
				'<div class="fs-wacts">' +
				'<button type="button" class="fs-btn" data-wact="scan"' + (state.scanning || state.busy ? ' disabled' : '') + '>' + (state.scanning ? '扫描中…' : '扫描附近 Wi-Fi') + '</button>' +
				'<button type="button" class="fs-btn" data-wact="new"' + (state.busy ? ' disabled' : '') + '>+ 添加</button>' +
				'</div></div>';

			if (state.form) {
				var f = state.form;
				var encOpts = [
					['psk2', 'WPA2-PSK（推荐）'],
					['sae-mixed', 'WPA2/WPA3 混合'],
					['sae', 'WPA3-SAE'],
					['psk-mixed', 'WPA/WPA2 混合'],
					['none', '开放（无密码）']
				].map(function(o) {
					return '<option value="' + o[0] + '"' + (f.encryption === o[0] ? ' selected' : '') + '>' + o[1] + '</option>';
				}).join('');
				html += '<div class="fs-wform fs-edit">' +
					'<div class="fs-wsec">' + (f.isEdit ? ('编辑 · ' + esc(f.ssid)) : '添加常用中继 Wi-Fi') + '</div>' +
					'<label>Wi-Fi 名称 (SSID)<input type="text" data-wf="ssid" maxlength="32" value="' + esc(f.ssid || '') + '"' + (f.isEdit ? ' disabled' : '') + ' placeholder="例如 Cafe_5G"></label>' +
					'<div class="fs-wform-grid">' +
					'<label>频段<select data-wf="band"><option value="5g"' + (f.band === '5g' ? ' selected' : '') + '>5 GHz（优先高速）</option><option value="2g"' + (f.band !== '5g' ? ' selected' : '') + '>2.4 GHz（穿墙远）</option></select></label>' +
					'<label>加密方式<select data-wf="enc">' + encOpts + '</select></label>' +
					'</div>' +
					'<label>密码<input type="password" data-wf="key" maxlength="63" autocomplete="new-password" value="' + esc(f.key || '') + '"' + (f.encryption === 'none' ? ' disabled' : '') + ' placeholder="' + (f.hasKey ? '已存记忆密码，留空保持不变' : '至少 8 位') + '"></label>' +
					'<label>地点备注（可选）<input type="text" data-wf="note" maxlength="24" value="' + esc(f.note || '') + '" placeholder="如：家里、常去咖啡馆、出差酒店"></label>' +
					'<label style="display:flex;align-items:center;gap:8px"><input type="checkbox" data-wf="pinned"' + (f.pinned ? ' checked' : '') + '>置顶（满 32 槽位时优先保留）</label>' +
					'<div class="fs-wacts">' +
					'<button type="button" class="fs-btn" data-wact="cancel-form">取消</button>' +
					'<button type="button" class="fs-btn" data-wact="save-only"' + (state.busy ? ' disabled' : '') + '>仅存入记忆</button>' +
					'<button type="button" class="fs-btn" data-wact="save-conn" style="background:var(--fs-ink);color:var(--fs-on-ink);border-color:var(--fs-ink)"' + (state.busy ? ' disabled' : '') + '>保存并连接</button>' +
					'</div></div>';
			}

			if (!profs.length) {
				html += '<div class="fs-note">还没有保存任何中继 Wi-Fi。可点击「扫描附近 Wi-Fi」或「+ 添加」。</div>';
			} else {
				html += '<div class="fs-wsec">已保存列表</div>';
				profs.forEach(function(p, idx) {
					var tags = '<span class="fs-tag">' + (p.band === '5g' ? '5G' : '2.4G') + '</span>';
					if (p.note) tags += '<span class="fs-tag pool">' + esc(p.note) + '</span>';
					if (p.pinned) tags += '<span class="fs-tag">置顶</span>';
					if (p.connected) tags += '<span class="fs-tag on">当前已连</span>';
					else if (p.active_slot) tags += '<span class="fs-tag me">待命槽位</span>';
					if (p.visible) tags += '<span class="fs-tag">附近 ' + esc(p.signal) + ' dBm</span>';
					html += '<div class="fs-wrow"><div class="m"><b>' + esc(p.ssid) + tags + '</b>' +
						'<small>' + (p.encryption === 'none' ? '开放网络' : (p.has_key ? '密码已保存' : '待补密码')) + '</small></div>' +
						'<div class="fs-wacts">' +
						'<button type="button" class="fs-btn" data-wact="conn" data-idx="' + idx + '"' + (state.busy ? ' disabled' : '') + '>' + (p.connected ? '重连' : '连接') + '</button>' +
						(!p.active_slot ? '<button type="button" class="fs-btn" data-wact="stage" data-idx="' + idx + '"' + (state.busy ? ' disabled' : '') + '>待命</button>' : '') +
						'<button type="button" class="fs-btn" data-wact="edit" data-idx="' + idx + '"' + (state.busy ? ' disabled' : '') + '>编辑</button>' +
						'<button type="button" class="fs-btn" data-wact="del" data-idx="' + idx + '"' + (state.busy || (d.route_mode === 'wifi_only' && p.connected) ? ' disabled' : '') + '>删除</button>' +
						'</div></div>';
				});
			}

			if (nearby.length) {
				html += '<div class="fs-wsec">附近可添加的 Wi-Fi</div>';
				nearby.forEach(function(n, nidx) {
					html += '<div class="fs-wrow"><div class="m"><b>' + esc(n.ssid) +
						'<span class="fs-tag">' + (n.band === '5g' ? '5G' : '2.4G') + '</span></b>' +
						'<small>信道 ' + esc(n.channel || '--') + ' · ' + esc(n.enc_label || n.encryption) + ' · ' + esc(wifiLabel(n.signal)) + '</small></div>' +
						'<div class="fs-wacts"><button type="button" class="fs-btn" data-wact="pick" data-nidx="' + nidx + '"' + (state.busy ? ' disabled' : '') + '>+ 填入</button></div></div>';
				});
			}
			box.innerHTML = html;
		}

		function reload(doScan) {
			if (doScan) state.scanning = true;
			render();
			return callWifiProfiles(!!doScan).then(function(r) {
				if (r && r.ok) state.data = r;
				else M.toast('读取失败：' + errText(r && r.error), { type: 'error' });
			}).catch(function() {
				M.toast('读取中继列表超时', { type: 'warn' });
			}).finally(function() {
				state.scanning = false;
				render();
			});
		}

		function readForm() {
			var ssidEl = box.querySelector('[data-wf="ssid"]');
			var bandEl = box.querySelector('[data-wf="band"]');
			var encEl = box.querySelector('[data-wf="enc"]');
			var keyEl = box.querySelector('[data-wf="key"]');
			var noteEl = box.querySelector('[data-wf="note"]');
			var pinEl = box.querySelector('[data-wf="pinned"]');
			return {
				ssid: state.form && state.form.isEdit ? state.form.ssid : String((ssidEl && ssidEl.value) || '').trim(),
				band: String((bandEl && bandEl.value) || '5g'),
				encryption: String((encEl && encEl.value) || 'psk2'),
				key: String((keyEl && keyEl.value) || ''),
				note: String((noteEl && noteEl.value) || '').trim(),
				pinned: !!(pinEl && pinEl.checked)
			};
		}

		box.addEventListener('change', function(ev) {
			if (ev.target && ev.target.getAttribute('data-wf') === 'enc' && state.form) {
				var f = readForm();
				state.form.ssid = f.ssid;
				state.form.band = f.band;
				state.form.encryption = f.encryption;
				state.form.key = f.encryption === 'none' ? '' : f.key;
				state.form.note = f.note;
				state.form.pinned = f.pinned;
				render();
			}
		});

		box.addEventListener('click', function(ev) {
			var b = ev.target.closest('[data-wact]');
			if (!b || b.disabled) return;
			var act = b.getAttribute('data-wact');
			var profs = (state.data && state.data.profiles) || [];
			var nearby = (state.data && state.data.nearby) || [];
			if (act === 'scan') {
				reload(true);
			} else if (act === 'new') {
				state.form = { isEdit: false, ssid: '', band: '5g', encryption: 'psk2', key: '', note: '', pinned: false, hasKey: false };
				render();
			} else if (act === 'cancel-form') {
				state.form = null;
				render();
			} else if (act === 'pick') {
				var n = nearby[Number(b.getAttribute('data-nidx'))];
				if (!n) return;
				state.form = { isEdit: false, ssid: n.ssid, band: n.band || '5g', encryption: n.encryption || 'psk2', key: '', note: '', pinned: false, hasKey: false };
				render();
			} else if (act === 'edit') {
				var ep = profs[Number(b.getAttribute('data-idx'))];
				if (!ep) return;
				state.form = { isEdit: true, ssid: ep.ssid, band: ep.band, encryption: ep.encryption, key: '', note: ep.note || '', pinned: !!ep.pinned, hasKey: !!ep.has_key };
				render();
			} else if (act === 'save-only' || act === 'save-conn') {
				var f = readForm();
				if (!f.ssid) { M.toast('请填写 Wi-Fi 名称', { type: 'warn' }); return; }
				var doConn = (act === 'save-conn');
				state.busy = true;
				render();
				callWifiProfileSave(f.ssid, f.key, f.encryption, f.band, f.note, f.pinned, doConn).then(function(r) {
					if (!r || !r.ok) {
						M.toast(errText(r && r.error), { type: 'error' });
						if (r && r.saved) { state.form = null; return reload(false); }
						return;
					}
					state.form = null;
					M.toast(doConn ? ('已保存并开始连接「' + f.ssid + '」') : ('已存入记忆「' + f.ssid + '」'), { type: 'success' });
					self.refreshSoon([800, 3500]);
					return reload(false);
				}).catch(function() {
					M.toast('请求中断，请刷新查看状态', { type: 'warn' });
				}).finally(function() {
					state.busy = false;
					render();
				});
			} else if (act === 'conn' || act === 'stage') {
				var tp = profs[Number(b.getAttribute('data-idx'))];
				if (!tp) return;
				var conn = (act === 'conn');
				state.busy = true;
				render();
				callWifiProfileUse(tp.ssid, conn).then(function(r) {
					if (!r || !r.ok) { M.toast(errText(r && r.error), { type: 'error' }); return; }
					M.toast(conn ? ('正在连接「' + tp.ssid + '」，Wi-Fi 将短暂切换…') : ('已将「' + tp.ssid + '」设为待命槽位（不断当前网络）'), { type: 'success' });
					self.refreshSoon([800, 3500]);
					return reload(false);
				}).catch(function() {
					M.toast('请求中断，请刷新查看状态', { type: 'warn' });
				}).finally(function() {
					state.busy = false;
					render();
				});
			} else if (act === 'del') {
				var dp = profs[Number(b.getAttribute('data-idx'))];
				if (!dp) return;
				state.busy = true;
				render();
				callWifiProfileDelete(dp.ssid).then(function(r) {
					if (!r || !r.ok) { M.toast(errText(r && r.error), { type: 'error' }); return; }
					M.toast('已从记忆删除「' + dp.ssid + '」', { type: 'success' });
					self.refreshSoon([500]);
					return reload(false);
				}).catch(function() {
					M.toast('删除请求中断，请刷新核实', { type: 'warn' });
				}).finally(function() {
					state.busy = false;
					render();
				});
			}
		});

		reload(false);
		M.confirmBox('常用中继 Wi-Fi 记忆列表', '', { content: box, okText: '完成' });
	},

	setMode: function(primary, auto, skipConfirm) {
		var self = this, s = this._sum;
		if (!s || this._busy.mode) return;
		var cur = modeOf(s.uplink && s.uplink.mode);
		var prevMode = s.uplink && s.uplink.mode;
		var p = primary || cur.primary, a = auto == null ? cur.auto : auto;
		var mode = p === 'wifi' ? (a ? 'wifi_first' : 'wifi_only') : (a ? 'cell_first' : 'cell_only');
		if (mode === prevMode) return;
		if (p === 'wifi' && !(s.uplink.wifi && (s.uplink.wifi.ssid || s.uplink.wifi.saved_count > 0))) {
			M.alertBox('还没有设置上级 Wi-Fi', '先添加至少一个常用中继 Wi-Fi（如家里或酒店），再回来切换。', { okText: '去添加' })
				.then(function() { self.manageWifiProfiles(); });
			return;
		}
		var wifiConnected = !!(s.uplink && s.uplink.wifi && s.uplink.wifi.connected);
		var modeLabel = modeName(mode);
		var ask = skipConfirm ? Promise.resolve(true)
			: (mode === 'wifi_only' && !wifiConnected)
				? M.confirmBox('上级 Wi-Fi 当前未连接，仍要切到「' + modeLabel + '」？',
					'现在没有连上上级 Wi-Fi，切成「' + modeLabel + '」后设备会立即断网，且不会自动切回流量卡。建议开启断线自动切换或取消。',
					{ okText: '仍要切换', danger: true })
				: M.confirmBox('切换为「' + modeLabel + '」？',
					'切换出口会影响所有已连接设备，当前连接可能短暂中断。',
					{ okText: '切换' });
		ask.then(function(ok) {
			if (!ok) return;
			self._busy.mode = true;
			self._modeFallback = null;
			self.paintMode(s);
			return callRouteMode(mode).then(function(r) {
				if (!r || !r.ok) {
					M.toast('切换没有成功：' + ((r && (r.error || r.reason)) || '未知原因'), { type: 'error' });
					return;
				}
				var checkOnline = function(attempt) {
					return new Promise(function(resolve) { setTimeout(resolve, 1500); }).then(function() {
						return callSummary().catch(function() { return null; });
					}).then(function(fresh) {
						if (fresh && fresh.ok) {
							var fu = fresh.uplink || {};
							var okNet = fu.kind === 'wifi' ? !!(fu.wifi && fu.wifi.connected) : (!!fu.wan_up && fu.kind !== 'none');
							if (fu.mode === mode && okNet) {
								self._modeFallback = null;
								M.toast('已切换并确认联网', { type: 'success' });
								self.paint(fresh);
								return;
							}
						}
						if (attempt < 2) return checkOnline(attempt + 1);
						self._modeFallback = { mode: prevMode, msg: '已切换到「' + modeLabel + '」，但当前出口尚未确认联网。' };
						M.toast('出口已切换，但尚未确认联网', { type: 'warn' });
						if (fresh && fresh.ok) self.paint(fresh);
					});
				};
				return checkOnline(0);
			}).catch(function() {
				M.toast('切换请求中断，请稍后看一下当前状态', { type: 'warn' });
			}).finally(function() {
				self._busy.mode = false;
				self.refreshSoon([800, 4000]);
				if (self._root && self._root.isConnected && self._sum) self.paintMode(self._sum);
			});
		});
	},

	revertMode: function() {
		var fb = this._modeFallback;
		if (!fb || !fb.mode) return;
		var m = modeOf(fb.mode);
		this.setMode(m.primary, m.auto, true);
	},

	toggleService: function(name, on) {
		var self = this, s = this._sum;
		if (!s || this._busy['svc_' + name]) return;
		var ask = (name === 'tailscale' && !on)
			? M.confirmBox('关闭回家通道？', '关闭后已配置的远程服务将无法访问，普通上网不受影响。', { okText: '关闭', danger: true })
			: (name === 'openclash' && on)
				? M.confirmBox('打开代理？', '打开后仅「已信任（自用 / 家人）」设备会经过 OpenClash，新连入和「访客」设备均保持普通直连。已信任设备上自己的代理建议先关掉。', { okText: '打开' })
				: Promise.resolve(true);
		ask.then(function(ok) {
			if (!ok) return;
			self._check = null; self.paintMode(s);
			self._busy['svc_' + name] = true;
			self.paintSvcs(s);
			return callService(name, on).then(function(r) {
				if (!r || !r.ok) M.toast('操作没有成功：' + ((r && r.error) || '未知原因'), { type: 'error' });
				else M.toast((name === 'tailscale' ? '回家通道' : '代理') + (on ? '正在打开…' : '正在关闭…'), { type: 'busy' });
			}).catch(function() {
				M.toast('请求中断，请稍后看一下当前状态', { type: 'warn' });
			}).finally(function() {
				setTimeout(function() { self._busy['svc_' + name] = false; self.refreshSoon([0]); }, 6000);
				self.refreshSoon([2500]);
			});
		});
	},

	recheckCards: async function() {
		var alive = () => this._root && this._root.isConnected;
		var busy = () => !this._sum || this._busy.card || this._sum.busy?.probe || this._sum.busy?.switching;
		if (this._busy.probe || busy()) return;
		this._busy.probe = true;
		this.paintSims(this._sum);
		try {
			var yes = await M.confirmBox('重新检测全部卡位？',
				'设备可能短暂切换卡位，期间网络会中断。检测结束后请核对当前上网卡。', { okText: '开始检测' });
			if (!yes || !alive() || busy()) return;
			var first = await callProbeStatus();
			if (!alive() || busy() || !first?.keys || first.keys.probe_running) return;
			var at = Number(first.keys.sim_cache?.checked_at || 0);
			var original = this._sum.active?.card;
			this._simMsg = '正在检测卡位，请勿重复操作…';
			this.paintSims(this._sum);
			var start = await callProbe();
			if (!start?.ok || !start.started) { this._simMsg = '设备未接受检测，请稍后再试。'; return; }
			for (let i = 0; i < 90 && alive(); i++) {
				await new Promise(resolve => setTimeout(resolve, 3000));
				if (!alive()) return;
				var st = await callProbeStatus().catch(() => null);
				if (!st?.keys || st.keys.probe_running || !(Number(st.keys.sim_cache?.checked_at) > at)) continue;
				var fresh = await callSummary();
				if (!fresh?.ok || fresh.busy?.probe || fresh.busy?.switching) continue;
				if (!alive()) return;
				this._simMsg = !original || original !== fresh.active?.card ? '卡位状态已更新，请核对当前上网卡。' :
					(st.keys.sim_cache.partial ? '部分卡位已重新检测，请核对各卡状态。' : '已重新检测，原上网卡已确认。');
				this.paint(fresh);
				return;
			}
			this._simMsg = '尚未确认检测结果，请到高级面板核对。';
		} catch (_) {
			this._simMsg = '暂未确认检测结果，请刷新核对，不要重复提交。';
		} finally {
			this._busy.probe = false;
			if (alive() && this._sum) this.paintSims(this._sum);
		}
	},

	runCheck: function() {
		var self = this;
		if (this._busy.check) return;
		this._busy.check = true;
		this._check = null;
		this.paintMode(this._sum);
		callNetcheck().then(function(r) { self._check = r || { ok: 0 }; })
			.catch(function() { self._check = { ok: 0 }; })
			.finally(function() { self._busy.check = false; self.paintMode(self._sum); });
	},

	runCameraCheck: function() {
		var self = this;
		if (this._busy.cam || (this._cam && !this._cam.done)) return;
		this._busy.cam = true;
		this._cam = null;
		this.paintMode(this._sum);
		callCameraCheck().then(function(r) {
			var cam = (r && r.camera) || { done: true, first: { ok: false, reason: 'error', text: '检测失败' }, second: { ok: false, reason: 'error', text: '检测失败' } };
			self._cam = cam;
			self._cameraDeadline = Date.now() + 32000;
			if (cam && !cam.done) {
				var job = cam.id;
				setTimeout(function() {
					if (self._root && self._root.isConnected && self._cam &&
					    self._cam.id === job && !self._cam.done) {
						self.updateCamera(null);
						self.paintMode(self._sum);
					}
				}, 32500);
			}
		}).catch(function() {
			self._cam = { done: true, ts: Math.floor(Date.now() / 1000), first: { ok: false, reason: 'error', text: '检测失败' }, second: { ok: false, reason: 'error', text: '检测失败' } };
		}).finally(function() {
			self._busy.cam = false;
			self.paintMode(self._sum);
		});
	},

	/* 与详细看板同一套护栏：提交前实时回读 → 提交 → 轮询任务 → 回读核验 → 分阶段回读蜂窝连通性 */
	switchCard: function(cid) {
		var self = this, s = this._sum;
		if (!s || this._busy.card || this._busy.probe || s.busy?.probe || s.busy?.switching) return;
		var card = null;
		(s.cards || []).forEach(function(c) { if (c.card === cid) card = c; });
		if (!card || card.active || card.valid !== true) return;
		var prevCard = this.activeCard(s);
		if (prevCard && prevCard.card !== cid && prevCard.valid === true) this._prevGoodCard = prevCard.card;
		var viaWifi = (s.clients || []).some(function(c) { return c.via === 'wifi'; });
		var peer = null;
		(s.cards || []).forEach(function(c) { if (c.card === card.peer) peer = c; });
		var peerNote = (!card.mounted && peer && !peer.empty && peer.mounted)
			? '「' + card.position + '」和「' + peer.position + '（' + peer.name + '）」共用一个通道，切过去后它会下线待机。' : '';
		M.confirmBox('切到「' + card.name + '」（' + card.position + '）？',
			peerNote + '切换时会断网十几秒到一分钟。' + (viaWifi ? '如果你正通过 Wi-Fi 连着 F50，Wi-Fi 本身不断，只是暂时上不了网。' : '') +
			'切换完成后页面会自动更新。', { okText: '切换' }).then(function(ok) {
			if (!ok) return;
			self._busy.card = cid;
			self._simRollbackCard = null;
			self._simMsg = '正在核对卡槽状态…';
			self.paintSims(s);
			var phys;
			return Promise.all([
				callPhysicalSim().catch(function() { return null; }),
				s.vowifi_installed ? callVowifiStatus().catch(function() { return null; }) : Promise.resolve(null)
			]).then(function(rows) {
				phys = rows[0];
				if (!SimCore.isValidPhysicalReadback(phys)) throw { structured: true, message: '读不到完整的卡槽状态，已取消切换。' };
				var slotIdx = SimCore.slotForCard(phys, cid);
				if (slotIdx < 0) throw { structured: true, message: '这张卡的卡槽映射还没就绪，已取消切换。' };
				if (s.vowifi_installed) {
					var vw = rows[1];
					if (vw && vw.ok) vw._fetchedAt = Date.now();
					var prot = SimCore.vowifiSlotProtected(vw, slotIdx);
					if (!prot || prot.protected) throw { structured: true, message: '这张卡所在通道的 VoWiFi 状态未确认或正在使用，请到高级模式处理。' };
				}
				var prefix = phys.model === 'f50pro' ? 'f50pro' : (phys.model === 'u30pro' ? 'u30pro' : 'v50');
				self._simMsg = '正在切到「' + card.name + '」，请稍候…';
				self.paintSims(s);
				return callDataSimSet(prefix + '-card-' + cid).then(function(r) {
					if (!r || typeof r !== 'object') throw { uncertain: true, message: '提交后没有收到回应。' };
					if (!r.ok || !r.id) {
						if (SimCore.isUncertainBackendError(r.error)) throw { uncertain: true, message: SimCore.simErrorMsg(M, r.error) };
						throw { structured: true, message: SimCore.simErrorMsg(M, r.error) };
					}
					return SimCore.pollDataSimJob(callDataSimStatus, r.id, {
						timeoutMs: 150000, M: M,
						isAlive: function() { return self._root && self._root.isConnected; },
						recheckHint: '刷新页面',
						onProgress: function() {
							self._simMsg = '正在切到「' + card.name + '」，等待卡位回读…';
							self.paintSims(self._sum);
						}
					});
				}, function() {
					throw { uncertain: true, message: '提交时网络中断，后台可能已经开始切换。' };
				}).then(function(done) {
					return SimCore.verifyOutcomeSnapshot(done, callPhysicalSim, function(snap) {
						return SimCore.parseCardId(snap.logical_cards[slotIdx]) === cid && SimCore.parseCardId(snap.active_card) === cid;
					});
				}).then(function(ver) {
					if (!ver.verified) throw { uncertain: true, message: ver.reason };
					self._simMsg = '已选中「' + card.name + '」，正在确认注册和拨号状态…';
					self.paintSims(self._sum);
					var waitCell = function(attempt) {
						return new Promise(function(resolve) { setTimeout(resolve, 2000); }).then(function() {
							return callSummary().catch(function() { return null; });
						}).then(function(fresh) {
							if (fresh && fresh.ok && fresh.active && fresh.active.card === cid) {
								if (fresh.active.registered && fresh.uplink && fresh.uplink.wan_up) {
									self._simRollbackCard = null;
									self._simMsg = fresh.uplink.kind === 'wifi'
										? '已切到「' + card.name + '」（当前走 Wi-Fi 中继，蜂窝待机就绪）。'
										: '已切到「' + card.name + '」，蜂窝网络已连通。';
									M.toast(fresh.uplink.kind === 'wifi' ? '已切到「' + card.name + '」（蜂窝待机）' : '已切到「' + card.name + '」，已联网', { type: 'success' });
									self.paint(fresh);
									return;
								}
							}
							if (attempt < 4) return waitCell(attempt + 1);
							var reg = !!(fresh && fresh.active && fresh.active.registered);
							var stateTxt = !reg ? '已选 · 未注册' : '已选 · 未拨通';
							self._simRollbackCard = (self._prevGoodCard && self._prevGoodCard !== cid) ? self._prevGoodCard : null;
							self._simMsg = '已选中「' + card.name + '」，但蜂窝尚未拨通（当前状态：' + stateTxt + '），可继续等待或返回上一张卡。';
							M.toast('已选中「' + card.name + '」，蜂窝尚未拨通', { type: 'warn' });
							if (fresh && fresh.ok) self.paint(fresh);
						});
					};
					return waitCell(0);
				});
			}).catch(function(err) {
				var msg = (err && err.message) || '切换没有成功';
				if (self._prevGoodCard && self._prevGoodCard !== cid) self._simRollbackCard = self._prevGoodCard;
				self._simMsg = err && err.uncertain
					? '结果待确认：' + msg + ' 请不要重复点击，稍等片刻刷新页面，或到高级模式核对卡槽。'
					: msg;
				M.toast(err && err.uncertain ? '切卡结果待确认' : msg, { type: err && err.uncertain ? 'warn' : 'error' });
			}).finally(function() {
				self._busy.card = null;
				self.refreshSoon([500, 5000]);
			});
		});
	}
});

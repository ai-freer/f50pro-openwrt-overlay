'use strict';
// Locally administered unicast addresses, allocated only within this fixture.
const testMac = id => [2, 0, 0, 0, 0, id].map(x => x.toString(16).padStart(2, '0')).join(':');
const assert = require('assert');
const fs = require('fs');
const path = require('path');
const { runUcode } = require('./ucode-sim');

const ROOT = path.resolve(__dirname, '../..');
const F50APP = path.join(ROOT, 'firmware/etc/f50pro-local/files/usr/libexec/rpcd/f50app');
const NETCHECK = path.join(ROOT, 'firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-netcheck');
const ACL_APP = path.join(ROOT, 'firmware/etc/f50pro-local/files/usr/share/rpcd/acl.d/f50app.json');
const ACL_WEB = path.join(ROOT, 'firmware/etc/f50pro-local/files/usr/share/rpcd/acl.d/luci-app-f50pro-companion.json');

function makeEnv({
  defaultDev = 'sipa_eth8', wanUp = true,
  dataSlot = 0,
  activeCard = 1,
  logicalCards = [2, 1],
  slotCards = { '0': '2', '1': '1' },
  temps = { board: 45, soc: 50, hottest: 50 },
  trafficBySlot = {},
  trafficDetailBySlot = {},
  files = {},
  popenMap = {},
  cameraCalls = [],
  wifiClients = [],
  uciDhcpMacs = {},
  policyResults = [0], busyLock = false, syncCalls = [],
} = {}) {
  const fsMock = {
    readfile: (p) => (p in files ? files[p] : null),
    readlink: () => '1234',
    stat: (p) => p in files ? {} : null,
    open: (p, mode) => ({ lock: op => !busyLock && op === 'xn' && /f50pro-(devices|security)\.lock$/.test(p), close: () => {} }),
    mkdir: () => true,
    writefile: (p, d) => { files[p] = d; return d.length; },
    chmod: () => true,
    rename: (a, b) => { files[b] = files[a]; delete files[a]; return true; },
    unlink: (p) => { delete files[p]; return true; },
    popen: (cmd) => {
      if (cmd.includes('f50pro-security-sync --rpc-locked')) {
        syncCalls.push(cmd);
        const status = policyResults.shift() ?? 1;
        return { close: () => {
          if (!status) delete files['/var/run/f50pro-security.pending'];
          return status;
        }};
      }
      if (cmd.includes('f50pro-camera start')) cameraCalls.push(cmd);
      for (const [k, v] of Object.entries(popenMap)) {
        if (cmd.includes(k)) return typeof v === 'function' ? v() : { read: () => v, close: () => 0 };
      }
      return { read: () => '', close: () => 0 };
    }
  };
  const ubusMock = {
    connect: () => ({
      call: (obj, method, args) => {
        if (obj === 'mu300dash' && method === 'physical_sim_get') {
          return { supported: true, ready: true, model: 'f50pro', board_id: 6, cards: [1, 2, 3, 4], logical_cards: logicalCards, active_card: activeCard, aliases: { '1': '测试网 A', '2': '测试网 B', '3': '测试卡 C' } };
        }
        if (obj === 'f50pro-repeater' && method === 'status') {
          return {
            route_mode: 'cell_first',
            default_route: { dev: defaultDev },
            sta: { connected: false, ssid: '' },
            keys: { sim_cache: { details: { '1': { valid: true, status: 'ok', last_probe: 'ok' }, '2': { valid: true, status: 'ok', last_probe: 'ok' }, '3': { valid: true, status: 'ok', last_probe: 'searching' }, '4': { status: 'no_sim' } } } }
          };
        }
        if (obj === 'mu300status' && method === 'status') {
          return { info: { uptime: 1000, temps, wan: { up: wanUp, device: 'sipa_eth8' }, wifi: { up: true, ssid: 'F50', clients: wifiClients }, traffic: trafficBySlot[args.slot] || null }, cell: { reg: { stat: 1 }, operator: { plmn: '00101' }, sig_src: 'nr' }, sig: { sig: { rsrp: -90, rsrq: -8, sinr: 15, band: 78 } } };
        }
        if (obj === 'unisoc.traffic' && method === 'get') {
          if (args.slot in trafficDetailBySlot) return trafficDetailBySlot[args.slot];
          return { status: trafficBySlot[args.slot] || { available: false } };
        }
        return null;
      }
    })
  };
  const uciMock = {
    cursor: () => ({
      get: (cfg, sec, opt) => {
        if (cfg === 'unisoc_modem' && opt === 'data_sim') return String(dataSlot);
        if (cfg === 'openclash' && opt === 'enable') return '0';
        if (cfg === 'dhcp' && opt === 'mac' && sec in uciDhcpMacs) return uciDhcpMacs[sec];
        return '';
      },
      foreach: () => {}
    })
  };
  const coreMock = {
    day_key: () => '2024-03-01',
    config: (c) => ({ monthly_gb: 0, daily_gb: 0, reset_day: 1, ...c }),
    status: (db) => ({
      plan_name: db.config.plan_name || '',
      monthly_limit: (db.config.monthly_gb || 0) * 1e9,
      daily_limit: (db.config.daily_gb || 0) * 1e9,
      today_used: 1234,
      cycle_used: 5678,
      over_limit: false,
      daily_over_limit: false,
      quota_blocked: false
    })
  };
  const baseFiles = {
    '/etc/unisoc-modem/cards/meta.json': JSON.stringify({
      pool_map: { '1': 'builtin_pool', '2': 'builtin_pool', '3': 'card3' },
      slot_cards: slotCards
    }),
    ...files
  };
  fsMock.readfile = (p) => (p in baseFiles ? baseFiles[p] : null);
  return { fsMock, ubusMock, uciMock, coreMock };
}

function callApp(method, args, envOpts) {
  const env = makeEnv(envOpts);
  const res = runUcode(F50APP, { argv: ['call', method], stdin: JSON.stringify(args || {}), ...env });
  assert.strictEqual(res.exitCode, 0, `${method} exitCode`);
  return JSON.parse(res.stdout);
}

// Queue state belongs to one active card, USB route generation and netdev.
{
  const state = { ok:true, primary:true, dev:'sipa_eth8', ifindex:7, at:100, slot:1, card:1, gen:'12', state:'stalled' };
  const sample = (change={}, opts={}) => callApp('summary',{},{
    files: { '/proc/uptime':'115.2 12.3', '/sys/class/net/sipa_eth8/ifindex':'7',
      '/run/f50pro-uplink-gen':'12\n', '/run/f50pro-cell-path.json':JSON.stringify({...state,...change}) }, ...opts
  }).uplink;
  for (const value of ['suspect','stalled','recovering']) {
    const up = sample({state:value});
    assert.strictEqual(up.cell_path,value);
    assert.strictEqual(up.wan_up,true);
  }
  for (const change of [{at:116},{at:89},{at:null},{slot:0},{card:3},{dev:'sipa_eth0'},
      {state:'healthy'},{primary:false},{ifindex:8},{gen:'13'},{ok:false}])
    assert.strictEqual(sample(change).cell_path,'unknown');
  assert.strictEqual(sample({}, {defaultDev:'phy0-sta0'}).cell_path,'unknown');
  assert.strictEqual(sample({}, {wanUp:false}).cell_path,'unknown');
  assert.strictEqual(callApp('summary',{},{}).uplink.cell_path,'unknown');
  console.log('Step 22 cellular path age, slot, identity and route checks passed');
}

// 1. R02: shared pool active slot priority + slot_cards mismatch guard + day_key + daily_over_limit
{
  const s = callApp('summary', {}, {
    dataSlot: 0, // stale UCI value, active_card=1 is actually on slot 1
    activeCard: 1,
    logicalCards: [2, 1],
    slotCards: { '0': '2', '1': '1' },
    trafficBySlot: {
      '0': { available: true, monthly_limit: 100e9, daily_limit: 10e9, today_used: 111, cycle_used: 111, over_limit: false, daily_over_limit: false },
      '1': { available: true, monthly_limit: 100e9, daily_limit: 10e9, today_used: 999, cycle_used: 888, over_limit: false, daily_over_limit: true }
    }
  });
  assert.strictEqual(s.day_key, '2024-03-01');
  assert.strictEqual(s.active.slot, 1, 'data_slot must follow active_card');
  const c1 = s.cards.find(c => c.card === 1);
  const c2 = s.cards.find(c => c.card === 2);
  const c3 = s.cards.find(c => c.card === 3);
  assert.strictEqual(c1.usage.today_used, 999, 'active slot must win for shared pool');
  assert.strictEqual(c2.usage.today_used, 999, 'peer in shared pool must read active slot');
  assert.strictEqual(c1.usage.daily_over_limit, true, 'daily_over_limit preserved');
  assert.strictEqual(c3.last_probe, 'searching', 'last_probe preserved');
  // Unsynced slot_cards must not cross-contaminate
  const sMismatch = callApp('summary', {}, {
    activeCard: 1,
    logicalCards: [2, 1],
    slotCards: { '0': '9', '1': '9' },
    trafficBySlot: {
      '1': { available: true, monthly_limit: 100e9, today_used: 999, cycle_used: 999 }
    }
  });
  assert.strictEqual(sMismatch.cards.find(c => c.card === 1).usage, null, 'unsynced slot_cards must not bind stale ledger');
  // R02: history() failure returns ledger_unavailable instead of fake empty 0 B
  const hFail = callApp('history', { card: 1 }, {
    trafficDetailBySlot: { '1': { error: 'read_failed' } }
  });
  assert.strictEqual(hFail.ok, 0);
  assert.strictEqual(hFail.error, 'ledger_unavailable');
  const hStorageErr = callApp('history', { card: 1 }, {
    trafficDetailBySlot: { '1': { status: { storage_error: true }, days: [] } }
  });
  assert.strictEqual(hStorageErr.ok, 0);
  assert.strictEqual(hStorageErr.error, 'ledger_unavailable');
  const hMissingPool = callApp('history', { card: 3 }, { logicalCards: [2, 1] });
  assert.strictEqual(hMissingPool.ok, 0);
  assert.strictEqual(hMissingPool.error, 'ledger_unavailable');
  const hGoodPool = callApp('history', { card: 3 }, {
    logicalCards: [2, 1],
    files: { '/etc/unisoc-modem/cards/pools/card3.json': JSON.stringify({ version: 1, config: { monthly_gb: 256, daily_gb: 8 }, days: { '2024-03-01': { rx: 10, tx: 20 } }, months: { '2024-03': { rx: 10, tx: 20 } } }) }
  });
  assert.strictEqual(hGoodPool.ok, 1);
  assert.strictEqual(hGoodPool.days[0].total, 30);
  // Step 18: one owner per pool, including an unmounted peer and a stale UCI slot.
  const detail = rx => ({ config: {}, days: [{ date: '2024-03-01', rx, tx: 0 }] });
  const shared = { trafficDetailBySlot: { '0': detail(11), '1': detail(88) } };
  for (const activeCard of [1, 2]) {
    for (const card of [1, 2]) {
      const h = callApp('history', { card }, { ...shared, activeCard });
      assert.strictEqual(h.card, card);
      assert.strictEqual(h.pool, 'builtin_pool');
      assert.strictEqual(h.day_key, '2024-03-01');
      assert.strictEqual(h.days[0].total, activeCard === 1 ? 88 : 11);
    }
  }
  const single = { ...shared, activeCard: 3, logicalCards: [3, 1], slotCards: { '0': '3', '1': '1' } };
  assert.strictEqual(callApp('history', { card: 2 }, single).days[0].total, 88);
  assert.strictEqual(callApp('history', { card: 3 }, single).days[0].total, 11);
  for (const failing of [{ slotCards: { '0': '3', '1': '1' } }, { slotCards: null }, { activeCard: 3 }]) {
    assert.strictEqual(callApp('history', { card: 1 }, { ...shared, ...failing }).error, 'ledger_unavailable');
  }
  for (const tr of [{ config: {} }, { days: [] }, { days: [{ date: '2024-03-01', rx: 1 }] },
      { ...detail(10), status: { storage_error: true } }]) {
    const h = callApp('history', { card: 2 }, { trafficDetailBySlot: { '0': detail(1), '1': tr } });
    assert.strictEqual(h.error, 'ledger_unavailable');
  }
  const moving = makeEnv(shared);
  const bus = moving.ubusMock.connect();
  let reads = 0;
  moving.ubusMock.connect = () => ({ call(obj, method, args) {
    const r = bus.call(obj, method, args);
    if (method === 'physical_sim_get' && ++reads > 1) r.active_card = 2;
    return r;
  } });
  const switched = runUcode(F50APP, { argv: ['call', 'history'], stdin: '{"card":1}', ...moving });
  assert.strictEqual(JSON.parse(switched.stdout).error, 'ledger_unavailable');
  console.log('Step 18 history owner, mapping, incomplete ledger and concurrent switch tests passed');
  // Balance regex self-test + default-off balance_disabled guard
  const bal = runUcode(F50APP, { argv: ['test-balance'], ...makeEnv() });
  assert.deepStrictEqual(JSON.parse(bal.stdout), [23.45, -1.2, 100, null]);
  const bqOff = callApp('balance_query', { card: 1 });
  assert.strictEqual(bqOff.ok, 0);
  assert.strictEqual(bqOff.error, 'balance_disabled');
  console.log('R02 backend shared pool / day_key / daily_over_limit / history error / balance tests passed');
}

// 2. R04: dual-sensor thermal classification (board 60/68, chip 85/92)
{
  const cases = [
    [70, 72, 'hot', 'board'],   // Codex red-team case 1
    [45, 80, 'normal', 'chip'], // Codex red-team case 2
    [63, 95, 'hot', 'chip'],
    [63, 87, 'warm', 'board'],
    [68, 91, 'hot', 'board'],
    [49, 93, 'hot', 'chip'],
    [null, 85, 'warm', 'chip'],
    [52, null, 'normal', 'board'],
    [67, 75, 'warm', 'board'],
    [38, 42, 'normal', 'chip'],
  ];
  for (const [board, soc, level, src] of cases) {
    const hottest = soc == null ? null : Math.max(board ?? -99, soc);
    const s = callApp('summary', {}, { temps: { board, soc, hottest } });
    assert.strictEqual(s.temp.level, level, `board=${board} soc=${soc} level`);
    assert.strictEqual(s.temp.alert_src, src, `board=${board} soc=${soc} src`);
    assert.strictEqual(s.temp.alert_temp, src === 'board' ? board : soc, `board=${board} soc=${soc} temp`);
  }
  console.log('R04 dual-sensor thermal tests (10 cases) passed');
}

// 3. S06: f50app.netcheck() does NOT trigger camera_start; cameracheck() DOES
{
  const camCalls1 = [];
  const nc = callApp('netcheck', {}, {
    cameraCalls: camCalls1,
    popenMap: { 'f50pro-netcheck': JSON.stringify({ ping: { avg_ms: 10, jitter_ms: 1, loss_pct: 0, advice: '良好' }, channels: { direct: { ok: true, http_code: '200' } } }) }
  });
  for (const [data,rc,reason] of [
    [{ping:{},channels:{direct:{reason:'route_changed',ok:false}}},0,'route_changed'],
    [{ping:{},channels:{direct:{ok:true}}},1,'netcheck_failed'],
    [{},0,'netcheck_failed']
  ]) {
    const rejected=callApp('netcheck',{}, {popenMap:{'f50pro-netcheck':()=>({
      read:()=>JSON.stringify(data),close:()=>rc
    })}});
    assert.deepStrictEqual(rejected,{ok:0,error:reason},'invalidated results are not reachability failures');
  }
  assert.strictEqual(nc.ok, 1);
  assert.strictEqual(camCalls1.length, 0, 'netcheck MUST NOT start camera probe');

  const camCalls2 = [];
  const cc = callApp('cameracheck', {}, {
    cameraCalls: camCalls2,
    popenMap: { 'f50pro-camera start': JSON.stringify({ id: 'abc', done: false, ts: 1709251200, first: { ok: false, reason: 'pending', text: '检测中…' }, second: { ok: false, reason: 'pending', text: '检测中…' } }) }
  });
  assert.strictEqual(cc.ok, 1);
  assert.strictEqual(camCalls2.length, 1, 'cameracheck MUST start camera probe');
  assert.strictEqual(cc.camera.id, 'abc');
  console.log('S06 netcheck/cameracheck decoupling tests passed');
}

// 4. R03: f50pro-netcheck direct HTTPS veto + uplink label
{
  const robots = 'User-agent: *\nDisallow: /private/\n';
  const trace = 'h=www.cloudflare.com\nts=123.5\ntls=TLSv1.3\n';
  function runNet({ dev, mode="cell_first", ssid, pingOut, curlCode, a = robots, b = trace, codeB = curlCode, rcB = 0, finalDev=dev, finalCard=1, route=dev, silent=false, switching=false }) {
    let reads=0, cardReads=0;
    const env = makeEnv({
      popenMap: {
        'mu300-physical-sim': JSON.stringify({ active_card: 1, logical_cards: [3, 1], aliases: { '1': '测试卡 A', '3': '测试卡 C' } }),
        'mu300dash status': JSON.stringify({ info: { wan: { up: true }, modem: { data_sim: 1 }, temps: { soc: 45 } } }),
        'mu300dash signal': JSON.stringify({ sig_src: 'nr', sig: { band: 78, rsrp: -95 } }),
        'f50pro-repeater status': () => ({read: () => JSON.stringify({ route_mode: mode,
          default_route: { dev: reads++ ? finalDev : dev }, sta: { connected: dev.includes('sta'), ssid } }), close:()=>0}),
        'ping -c': pingOut,
        'www.baidu.com/robots.txt': a + '\n' + curlCode,
        'www.cloudflare.com/cdn-cgi/trace': () => ({ read: () => b + '\n' + codeB, close: () => rcB }),
        'nslookup -type=AAAA': '0',
        'f50pro-homecheck': JSON.stringify({ ok: true, channel: { ok: true, reason: 'ok', text: '通' }, services: { ok: true, reason: 'ok', text: '服务 6/6 页可用' } }),
        'pidof clash': ''
      }
    });
    if(switching) env.fsMock.stat = p => p==='/run/unisoc-data-sim-switch' ? {} : null;
    const popen = env.fsMock.popen;
    env.fsMock.popen = cmd => {
      if(silent) assert(!/curl |ping -c|nslookup |f50pro-homecheck/.test(cmd),'forbidden egress: '+cmd);
      if(cmd.includes('ip -4 route get')) return {read:()=> '223.5.5.5 dev '+route,close:()=>0};
      if(cmd.includes('mu300-physical-sim') && cardReads++>0)
        return {read:()=>JSON.stringify({active_card:finalCard}),close:()=>0};
      if (cmd.includes('www.baidu.com/robots.txt') || cmd.includes('www.cloudflare.com/cdn-cgi/trace'))
        assert(cmd.includes("--interface 'if!" + dev + "'"));
      return popen(cmd);
    };
    const res = runUcode(NETCHECK, { argv: ['--json'], ...env });
    assert.strictEqual(res.exitCode, 0);
    return JSON.parse(res.stdout);
  }
  const goodPing = '64 bytes from 223.5.5.5: time=10 ms\n64 bytes from 223.5.5.5: time=11 ms\n6 packets transmitted, 6 packets received, 0% packet loss';
  const rFailHttps = runNet({ dev: 'sipa_eth8', mode: 'cell_first', ssid: '', pingOut: goodPing, curlCode: '000' });
  assert(!rFailHttps.ping.advice.includes('适合视频会议') && !rFailHttps.ping.advice.includes('良好'), 'HTTPS failure must veto good advice');
  assert(rFailHttps.ping.advice.includes('不建议视频会议'), 'HTTPS failure must warn against video meeting');

  const rWifi = runNet({ dev: 'phy0-sta0', mode: 'wifi_first', ssid: 'Hotel-5G', pingOut: goodPing, curlCode: '200' });
  assert.strictEqual(rWifi.uplink.kind, 'wifi');
  assert(rWifi.uplink.label.includes('Hotel-5G'));
  assert(rWifi.ping.advice.includes('非流量卡质量'), 'Wi-Fi uplink must disclaim not cellular quality');

  assert.strictEqual(rWifi.channels.direct.passed, 2);
  assert(!JSON.stringify(rWifi).includes('TLSv1.3'), 'never expose the trace body');
  for (const [options, expected] of [
    [{ a: '<html>portal</html>' }, 'body'],
    [{ b: trace.replace('www.cloudflare.com', 'other.example') }, 'body'],
    [{ a: '', b: '' }, 'body'], [{ b: trace + '<form>' }, 'body'],
    [{ codeB: '301' }, 'http'], [{ curlCode: '302', codeB: '200' }, 'http'],
    [{ rcB: 28 }, 'transport'], [{ codeB: '000' }, 'transport']
  ]) {
    const res = runNet({ dev: 'sipa_eth8', pingOut: goodPing, curlCode: '200', ...options });
    assert.strictEqual(res.channels.direct.ok, false);
    assert(res.channels.direct.targets.some(v => v.reason === expected));
    assert(!res.ping.advice.includes('适合视频会议'));
    assert(res.ping.advice.includes('不建议视频会议'));
  }
  for (const opts of [{dev:'sipa_eth0',finalDev:'phy0-sta0'}, {dev:'sipa_eth0',finalCard:4},
      {dev:'sipa_eth0',mode:'wifi_only',silent:true},{dev:'sipa_eth0',mode:null,silent:true},
      {dev:'sipa_eth0',route:'phy0-sta0',silent:true},{dev:'sipa_eth0',switching:true,silent:true},
      {dev:'phy0-sta0',mode:'cell_only',silent:true},{dev:'unrecognized',silent:true}]) {
    const result=runNet({pingOut:goodPing,curlCode:'200',...opts});
    assert.strictEqual(result.channels.direct.ok,false);
    assert(!result.ping.advice.includes('适合视频会议'));
  }
  const rNone = runNet({ dev: '', mode: 'cell_only', ssid: '', pingOut: '100% packet loss', curlCode: '000' });
  assert.strictEqual(rNone.uplink.kind, 'none');
  assert(rNone.ping.advice.includes('无可用默认出口'));
  console.log('R03 f50pro-netcheck veto & uplink attribution tests passed');
}

// 5. S04: f50app.json least-privilege matches Transport.swift allowlist
{
  const appAcl = JSON.parse(fs.readFileSync(ACL_APP, 'utf8')).f50app;
  const webAcl = JSON.parse(fs.readFileSync(ACL_WEB, 'utf8'))['luci-app-f50pro-companion'];
  const appMethods = new Set([...appAcl.read.ubus.f50app, ...appAcl.write.ubus.f50app]);
  const expected = new Set(['summary', 'switch_status', 'switch_card', 'route_mode', 'service', 'netcheck', 'cameracheck']);
  assert.deepStrictEqual(appMethods, expected, 'f50app ACL must only allow 7 methods');
  for (const forbidden of ['history', 'device_set', 'balance_query', 'balance_get']) {
    assert(!appMethods.has(forbidden), `f50app ACL must not expose ${forbidden}`);
  }
  const webMethods = new Set([...webAcl.read.ubus.f50app, ...webAcl.write.ubus.f50app]);
  for (const m of ['history', 'device_set', 'balance_query', 'balance_get', 'cameracheck']) {
    assert(webMethods.has(m), `web ACL must allow ${m}`);
  }
  console.log('S04 ACL least-privilege test passed');
}

// 6. S02/S03: Default-guest trusted-MAC whitelist + USB protection (using example MACs / RFC 5737 IPs)
{
  const usbMac = testMac(1);
  const gadgetMac = testMac(2);
  const dynUsbMac = testMac(3);
  const familyMac = testMac(4);
  const newMac = testMac(5);

  const usbDeny = callApp('device_set', { mac: usbMac, name: 'HostUSB', owner: 'guest' }, {
    uciDhcpMacs: { mac_usb_ncm: usbMac }
  });
  assert.strictEqual(usbDeny.ok, 0);
  assert.strictEqual(usbDeny.error, 'usb_cannot_be_guest');

  const gadgetDeny = callApp('device_set', { mac: gadgetMac, name: 'GadgetUSB', owner: 'guest' }, {
    files: { '/sys/kernel/config/usb_gadget/u30pro/functions/ncm.usb0/host_addr': gadgetMac + '\n' }
  });
  assert.strictEqual(gadgetDeny.ok, 0);
  assert.strictEqual(gadgetDeny.error, 'usb_cannot_be_guest');

  const usbBridgeDeny = callApp('device_set', { mac: dynUsbMac, name: 'DynamicUSB', owner: 'guest' }, {
    popenMap: { 'bridge fdb show br br-lan dev usb0': dynUsbMac + ' master br-lan\n' }
  });
  assert.strictEqual(usbBridgeDeny.ok, 0);
  assert.strictEqual(usbBridgeDeny.error, 'usb_cannot_be_guest');

  const files = {
    '/etc/f50app/devices.json': JSON.stringify({
      [familyMac]: { name: 'FamilyPhone', owner: 'me' }
    })
  };
  const s = callApp('summary', {}, {
    files,
    uciDhcpMacs: { mac_usb_ncm: usbMac },
    wifiClients: [
      { mac: familyMac, ip: '192.0.2.120', signal: -50 },
      { mac: newMac, ip: '192.0.2.121', signal: -60 }
    ],
    popenMap: { 'ip -4 neigh show dev br-lan': '192.0.2.12 lladdr ' + usbMac + ' REACHABLE\n' }
  });
  const byMac = Object.fromEntries(s.clients.map(c => [c.mac, c]));
  assert.strictEqual(byMac[usbMac].owner, 'me', 'USB client must always be trusted');
  assert.strictEqual(byMac[familyMac].owner, 'me', 'listed Wi-Fi client must be trusted');
  assert.strictEqual(byMac[newMac].owner, 'guest', 'unknown Wi-Fi client must default to guest');

  const wifiFamily = callApp('device_set', { mac: newMac, name: 'TrustedPhone', owner: 'family' }, { files });
  assert.strictEqual(wifiFamily.ok, 1);
  assert.strictEqual(JSON.parse(files['/etc/f50app/devices.json'])[newMac].owner, 'me');

  const wifiGuest = callApp('device_set', { mac: newMac, name: 'Visitor', owner: 'guest' }, { files });
  assert.strictEqual(wifiGuest.ok, 1);
  assert.strictEqual(JSON.parse(files['/etc/f50app/devices.json'])[newMac].owner, undefined);
  assert.strictEqual(JSON.parse(files['/etc/f50app/devices.json'])[newMac].name, 'Visitor');

  const wifiClear = callApp('device_set', { mac: newMac, name: '', owner: 'guest' }, { files });
  assert.strictEqual(wifiClear.ok, 1);
  assert.strictEqual(JSON.parse(files['/etc/f50app/devices.json'])[newMac], undefined);
  console.log('S02/S03 default-guest whitelist & USB protection tests passed');
}

{
  const mac = testMac(18);
  const file = '/etc/f50app/devices.json';
  const pending = '/var/run/f50pro-security.pending';
  const opts = { files: { [file]: '{}' }, syncCalls: [], popenMap: {
    'ip -4 neigh': '192.0.2.1 lladdr ' + mac + ' REACHABLE\n'
  }};
  const client = callApp('summary', {}, opts).clients[0];
  assert.deepStrictEqual([client.via, client.owner], ['unknown','guest']);
  const rename = {mac, name:'Rename', owner:'keep'};
  assert(callApp('device_set', rename, opts).ok);
  assert(!JSON.parse(opts.files[file])[mac].owner && !opts.syncCalls.length);
  opts.files[file]=JSON.stringify({[mac]:{owner:'me'}});
  assert(callApp('device_set', rename, opts).ok);
  assert.strictEqual(JSON.parse(opts.files[file])[mac].owner, 'me');
  assert.strictEqual(callApp('device_set', rename, {...opts,busyLock:true}).error,'device_busy');
  const r=callApp('device_set',{mac,name:'G',owner:'guest'},{...opts,policyResults:[1,1]});
  assert(!r.ok && r.saved && r.error==='policy_pending');
  assert.strictEqual(opts.syncCalls.length,2);
  assert(!JSON.parse(opts.files[file])[mac].owner && opts.files[pending]);
  assert(callApp('summary',{},opts).policy_pending);
  assert(callApp('device_set',rename,{...opts,policyResults:[1,0]}).verified);
  assert(!opts.files[pending]);
  opts.files[file]='corrupt';
  assert.strictEqual(callApp('device_set',rename,opts).error,'profiles_unavailable');
  assert.strictEqual(opts.files[file],'corrupt');
  console.log('Step 18 unknown neighbor, rename, busy, failed revocation, retry and corrupt profiles passed');
}

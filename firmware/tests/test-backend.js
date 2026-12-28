'use strict';
// Locally administered unicast addresses, allocated only within this fixture.
const testMac = id => [2, 0, 0, 0, 0, id].map(x => x.toString(16).padStart(2, '0')).join(':');
const assert = require('assert');
const fs = require('fs');
const path = require('path');
const { runUcode } = require('./ucode-sim');

const ROOT = path.resolve(__dirname, '../..');
const WIFI_PROFILES = path.join(ROOT, 'firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-wifi-profiles');
const F50APP = path.join(ROOT, 'firmware/etc/f50pro-local/files/usr/libexec/rpcd/f50app');
const NETCHECK = path.join(ROOT, 'firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-netcheck');
const ACL_APP = path.join(ROOT, 'firmware/etc/f50pro-local/files/usr/share/rpcd/acl.d/f50app.json');
const ACL_WEB = path.join(ROOT, 'firmware/etc/f50pro-local/files/usr/share/rpcd/acl.d/luci-app-f50pro-companion.json');

function makeEnv({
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
    open: (p, mode) => ({ lock: op => !busyLock && op === 'xn' && /f50pro-(devices|security|wifi-profiles)\.lock$/.test(p), close: () => {} }),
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
        if (cmd.includes(k)) return { read: () => v, close: () => 0 };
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
            default_route: { dev: 'sipa_eth8' },
            sta: { connected: false, ssid: '' },
            keys: { sim_cache: { details: { '1': { valid: true, status: 'ok', last_probe: 'ok' }, '2': { valid: true, status: 'ok', last_probe: 'ok' }, '3': { valid: true, status: 'ok', last_probe: 'searching' }, '4': { status: 'no_sim' } } } }
          };
        }
        if (obj === 'mu300status' && method === 'status') {
          return { info: { uptime: 1000, temps, wan: { up: true, device: 'sipa_eth8' }, wifi: { up: true, ssid: 'F50', clients: wifiClients }, traffic: trafficBySlot[args.slot] || null }, cell: { reg: { stat: 1 }, operator: { plmn: '00101' }, sig_src: 'nr' }, sig: { sig: { rsrp: -90, rsrq: -8, sinr: 15, band: 78 } } };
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
  function runNet({ dev, mode, ssid, pingOut, curlCode }) {
    const env = makeEnv({
      popenMap: {
        'mu300-physical-sim': JSON.stringify({ active_card: 1, logical_cards: [3, 1], aliases: { '1': '测试卡 A', '3': '测试卡 C' } }),
        'mu300dash status': JSON.stringify({ info: { wan: { up: true }, modem: { data_sim: 1 }, temps: { soc: 45 } } }),
        'mu300dash signal': JSON.stringify({ sig_src: 'nr', sig: { band: 78, rsrp: -95 } }),
        'f50pro-repeater status': JSON.stringify({ route_mode: mode, default_route: { dev }, sta: { connected: dev.includes('sta'), ssid } }),
        'ping -c': pingOut,
        'curl -s': curlCode,
        'nslookup -type=AAAA': '0',
        'f50pro-homecheck': JSON.stringify({ ok: true, channel: { ok: true, reason: 'ok', text: '通' }, services: { ok: true, reason: 'ok', text: '服务 6/6 页可用' } }),
        'pidof clash': ''
      }
    });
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
  for (const forbidden of ['history', 'device_set', 'balance_query', 'balance_get', 'wifi_profiles', 'wifi_profile_save', 'wifi_profile_use', 'wifi_profile_delete']) {
    assert(!appMethods.has(forbidden), `f50app ACL must not expose ${forbidden}`);
  }
  const webMethods = new Set([...webAcl.read.ubus.f50app, ...webAcl.write.ubus.f50app]);
  for (const m of ['history', 'device_set', 'balance_query', 'balance_get', 'cameracheck', 'wifi_profiles', 'wifi_profile_save', 'wifi_profile_use', 'wifi_profile_delete']) {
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

// 8. 32-slot saved Wi-Fi repeater profiles & select-best picker
{
  const files = {};
  const uciStore = {
    'wireless.wwan_sta.ssid': 'HomeNet',
    'wireless.wwan_sta.encryption': 'psk2',
    'wireless.wwan_sta.key': 'home-secret-1',
    'wireless.wwan_sta.f50pro_band': '5g',
    'wireless.wwan_sta.disabled': '1'
  };
  let repMode = 'cell_only';
  let repConnected = false;
  let repSsid = 'HomeNet';
  let scanAir = [
    { ssid: 'Cafe_5G', band: 5, channel: 149, signal: -65, encryption: { enabled: true, wpa: [2] } },
    { ssid: 'Cafe_5G', band: 2, channel: 6, signal: -59, encryption: { enabled: true, wpa: [2] } },
    { ssid: 'Unknown_AP', band: 5, channel: 36, signal: -50, encryption: { enabled: true, wpa: [2] } }
  ];
  const connectCalls = [];
  const makeWifiEnv = () => {
    const fsMock = {
      readfile: (p) => (p in files ? files[p] : null),
      readlink: () => '42',
      stat: (p) => (p in files ? {} : null),
      open: (p) => ({ lock: (op) => op === 'xn' && /f50pro-wifi-profiles\.lock$/.test(p), close: () => {} }),
      mkdir: () => true,
      writefile: (p, d) => { files[p] = d; return d.length; },
      chmod: () => true,
      rename: (a, b) => { files[b] = files[a]; delete files[a]; return true; },
      unlink: (p) => { delete files[p]; return true; },
      popen: () => ({ read: () => '', close: () => 0 })
    };
    const uciMock = {
      cursor: () => ({
        get: (cfg, sec, opt) => {
          if (cfg === 'unisoc_modem' && opt === 'data_sim') return '1';
          if (cfg === 'openclash' && opt === 'enable') return '0';
          return uciStore[`${cfg}.${sec}.${opt}`] || '';
        },
        set: (cfg, sec, opt, val) => { if (val !== undefined) uciStore[`${cfg}.${sec}.${opt}`] = String(val); },
        delete: (cfg, sec, opt) => { delete uciStore[`${cfg}.${sec}.${opt}`]; },
        commit: () => true,
        foreach: () => {}
      })
    };
    const ubusMock = {
      connect: () => ({
        call: (obj, method, args) => {
          if (obj === 'f50pro-repeater' && method === 'status') {
            return { route_mode: repMode, default_route: { dev: 'sipa_eth8' }, sta: { connected: repConnected, ssid: repSsid }, keys: { sim_cache: { details: {} } } };
          }
          if (obj === 'f50pro-repeater' && method === 'scan') {
            return { ok: 1, results: [{ ssid: 'Cafe_5G', band: '5g', channel: 149, signal: -65, encryption: 'psk2', enc_label: 'WPA2' }, { ssid: 'Unknown_AP', band: '5g', channel: 36, signal: -50, encryption: 'psk2', enc_label: 'WPA2' }] };
          }
          if (obj === 'f50pro-repeater' && method === 'connect') {
            connectCalls.push(args);
            return { ok: 1 };
          }
          if (obj === 'iwinfo' && method === 'scan') {
            return { results: scanAir };
          }
          if (obj === 'mu300dash' && method === 'physical_sim_get') {
            return { supported: true, ready: true, model: 'f50pro', board_id: 6, cards: [1, 2, 3, 4], logical_cards: [3, 1], active_card: 1, aliases: {} };
          }
          if (obj === 'mu300status' && method === 'status') {
            return { info: { uptime: 100, wan: { up: true }, wifi: { up: true, clients: [] } }, cell: { reg: { stat: 1 } }, sig: { sig: {} } };
          }
          if (obj === 'unisoc.traffic' && method === 'get') return { status: { available: false } };
          return null;
        },
        disconnect: () => {}
      })
    };
    const coreMock = { day_key: () => '2026-12-28', config: (c) => c, status: () => ({}) };
    return { fsMock, uciMock, ubusMock, coreMock };
  };

  // Auto-imports HomeNet from UCI and never leaks key in RPC output
  const rList = JSON.parse(runUcode(F50APP, { argv: ['call', 'wifi_profiles'], stdin: JSON.stringify({ scan: true }), ...makeWifiEnv() }).stdout);
  assert.strictEqual(rList.ok, 1);
  assert.strictEqual(rList.max, 32);
  assert.strictEqual(rList.profiles.length, 1);
  assert.strictEqual(rList.profiles[0].ssid, 'HomeNet');
  assert.strictEqual(rList.profiles[0].has_key, true);
  assert(!('key' in rList.profiles[0]), 'RPC must never expose plaintext key');
  assert(rList.nearby.some(n => n.ssid === 'Cafe_5G'));

  // Save Cafe_5G with note, then update note with empty key inheriting stored key
  const rSave = JSON.parse(runUcode(F50APP, { argv: ['call', 'wifi_profile_save'], stdin: JSON.stringify({ ssid: 'Cafe_5G', key: 'cafe-pass-99', encryption: 'psk2', band: '5g', note: '常去咖啡馆', connect: false }), ...makeWifiEnv() }).stdout);
  assert.strictEqual(rSave.ok, 1);
  assert.strictEqual(rSave.count, 2);
  const rEdit = JSON.parse(runUcode(F50APP, { argv: ['call', 'wifi_profile_save'], stdin: JSON.stringify({ ssid: 'Cafe_5G', key: '', encryption: 'psk2', band: '5g', note: '咖啡馆二楼', pinned: true, connect: false }), ...makeWifiEnv() }).stdout);
  assert.strictEqual(rEdit.ok, 1);
  const stored = JSON.parse(files['/etc/f50app/wifi-profiles.json']).profiles;
  assert.strictEqual(stored.find(p => p.ssid === 'Cafe_5G').key, 'cafe-pass-99');
  assert.strictEqual(stored.find(p => p.ssid === 'Cafe_5G').note, '咖啡馆二楼');
  assert.strictEqual(stored.find(p => p.ssid === 'Cafe_5G').pinned, true);

  // select-best chooses Cafe_5G on 5g (score -65+8+3=-54 beats 2g -59+3=-56)
  const rPick = JSON.parse(runUcode(WIFI_PROFILES, { argv: ['select-best'], ...makeWifiEnv() }).stdout);
  assert.strictEqual(rPick.ok, 1);
  assert.strictEqual(rPick.matched, true);
  assert.strictEqual(rPick.ssid, 'Cafe_5G');
  assert.strictEqual(rPick.band, '5g');
  assert.strictEqual(uciStore['wireless.wwan_sta.ssid'], 'Cafe_5G');
  assert.strictEqual(uciStore['wireless.wwan_sta.disabled'], '1', 'select-best must not mutate disabled flag');

  // No matching AP on air keeps current staged SSID unchanged
  scanAir = [{ ssid: 'OtherNet', band: 5, channel: 149, signal: -50, encryption: { enabled: true, wpa: [2] } }];
  const rMiss = JSON.parse(runUcode(WIFI_PROFILES, { argv: ['select-best'], ...makeWifiEnv() }).stdout);
  assert.strictEqual(rMiss.matched, false);
  assert.strictEqual(uciStore['wireless.wwan_sta.ssid'], 'Cafe_5G');

  // wifi_profile_use connect:false stages HomeNet; connect:true calls f50pro-repeater.connect
  const rStage = JSON.parse(runUcode(F50APP, { argv: ['call', 'wifi_profile_use'], stdin: JSON.stringify({ ssid: 'HomeNet', connect: false }), ...makeWifiEnv() }).stdout);
  assert.strictEqual(rStage.staged, true);
  assert.strictEqual(uciStore['wireless.wwan_sta.ssid'], 'HomeNet');
  const rConn = JSON.parse(runUcode(F50APP, { argv: ['call', 'wifi_profile_use'], stdin: JSON.stringify({ ssid: 'Cafe_5G', connect: true }), ...makeWifiEnv() }).stdout);
  assert.strictEqual(rConn.connected, true);
  assert.strictEqual(connectCalls.length, 1);
  assert.strictEqual(connectCalls[0].ssid, 'Cafe_5G');

  // wifi_only connected guard blocks deleting active sole uplink
  repMode = 'wifi_only'; repConnected = true; repSsid = 'HomeNet';
  const rDenyDel = JSON.parse(runUcode(F50APP, { argv: ['call', 'wifi_profile_delete'], stdin: JSON.stringify({ ssid: 'HomeNet' }), ...makeWifiEnv() }).stdout);
  assert.strictEqual(rDenyDel.ok, 0);
  assert.strictEqual(rDenyDel.error, 'active_in_wifi_only');

  // Fill up to 32 slots and confirm 33rd evicts oldest unpinned slot (not pinned Cafe_5G, not current HomeNet)
  repMode = 'cell_only'; repConnected = false;
  const bulk = JSON.parse(files['/etc/f50app/wifi-profiles.json']);
  for (let i = bulk.profiles.length; i < 32; i++) {
    bulk.profiles.push({ ssid: `Spot_${i}`, band: '5g', encryption: 'psk2', key: `pass-${i}-1234`, note: '', pinned: false, created_at: 100 + i, updated_at: 100 + i, last_used_at: 100 + i });
  }
  files['/etc/f50app/wifi-profiles.json'] = JSON.stringify(bulk);
  const rEvict = JSON.parse(runUcode(F50APP, { argv: ['call', 'wifi_profile_save'], stdin: JSON.stringify({ ssid: 'Hotel_New', key: 'hotel-1234', encryption: 'psk2', band: '5g', note: '酒店', connect: false }), now: 1798290100, ...makeWifiEnv() }).stdout);
  assert.strictEqual(rEvict.ok, 1);
  assert.strictEqual(rEvict.count, 32);
  const afterEvict = JSON.parse(files['/etc/f50app/wifi-profiles.json']).profiles.map(p => p.ssid);
  assert(afterEvict.includes('Hotel_New') && afterEvict.includes('Cafe_5G') && afterEvict.includes('HomeNet'));
  assert(!afterEvict.includes('Spot_2'), 'oldest unpinned slot should be evicted');

  // Deleting staged HomeNet automatically falls back to newest remaining profile
  const rDel = JSON.parse(runUcode(F50APP, { argv: ['call', 'wifi_profile_delete'], stdin: JSON.stringify({ ssid: 'HomeNet' }), ...makeWifiEnv() }).stdout);
  assert.strictEqual(rDel.ok, 1);
  assert.strictEqual(uciStore['wireless.wwan_sta.ssid'], 'Hotel_New');

  // Summary reports saved_count & saved_max
  const rSum = JSON.parse(runUcode(F50APP, { argv: ['call', 'summary'], stdin: '{}', ...makeWifiEnv() }).stdout);
  assert.strictEqual(rSum.uplink.wifi.saved_count, 31);
  assert.strictEqual(rSum.uplink.wifi.saved_max, 32);
  console.log('Saved Wi-Fi repeater profiles (32-slot) & select-best tests passed');
}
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

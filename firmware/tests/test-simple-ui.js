'use strict';
// Locally administered unicast addresses, allocated only within this fixture.
const testMac = id => [2, 0, 0, 0, 0, id].map(x => x.toString(16).padStart(2, '0')).join(':');
const assert = require('assert');
const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '../..');
const SIMPLE = path.join(ROOT, 'firmware/etc/f50pro-local/files/www/luci-static/resources/view/mu300/simple.js');
function exampleResult() {
  const frame = { ok: true, reason: 'ok', text: '首帧 10.0 秒 · 640×480', width: 640, height: 480, ms: 10000 };
  return { ok: 1, channels: { home: {
    channel: { ok: true, reason: 'ok', text: '通' },
    services: { ok: true, reason: 'ok', text: '服务 6/6 页可用' }
  } }, camera: { id: 'sample', done: true, first: { ...frame }, second: { ...frame } } };
}
const src = fs.readFileSync(SIMPLE, 'utf8');

// Helper to instantiate simple.js with mock rpc / M / setTimeout
function makeView({ rpcImpl, confirmBox = async () => true, toast = () => {}, SimCore = {} } = {}) {
  const rpc = { declare: (spec) => (...args) => rpcImpl ? rpcImpl(spec, ...args) : Promise.resolve({}) };
  const M = {
    confirmBox,
    alertBox: async () => true,
    toast,
    fmtTrafficBytes: (n) => `${n} B`,
    fmtUptime: () => '1h'
  };
  const v = Function('view', 'rpc', 'M', 'R', 'SimCore', 'setTimeout', src)(
    { extend: (x) => x }, rpc, M, {}, SimCore, (fn) => fn()
  );
  v._els = {};
  v.q = (k) => (v._els[k] || (v._els[k] = { innerHTML: '', textContent: '' }));
  v._busy = {};
  v._bal = {};
  v._balTimers = {};
  v._root = { isConnected: true };
  return v;
}

(async () => {
  // 1. R01: 5 cellular status scenarios + last_probe=searching
  {
    const o = makeView();
    for (const [registered, wan_up, kind, label] of [
      [false, true, 'wifi', '已选 · 未注册'],
      [true, false, 'wifi', '已选 · 未拨通'],
      [true, true, 'wifi', '蜂窝待机'],
      [true, true, 'cell', '已拨号'],
      [true, true, 'none', '已选中']
    ]) {
      o.paintSims({
        active: { registered },
        uplink: { wan_up, kind },
        cards: [
          { active: true, card: 1, name: '1', position: '内置卡 1' },
          { card: 3, name: '3', position: '外置卡 2', valid: true, last_probe: 'searching' }
        ]
      });
      assert(o._els.sims.innerHTML.includes(label), `expected ${label}`);
      assert(o._els.sims.innerHTML.includes('上次搜网中'));
      assert(o._els.sims.innerHTML.includes('切到这张'));
    }
    console.log('R01 5 live cellular status scenarios passed');
  }

  // 2. R01: recheckCards 5 scenarios
  {
    async function scenario(ok, mode) {
      let calls = 0, count = 0, painted = false;
      const s = { active: { card: 1 }, cards: [{ card: 2, valid: false, status: 'unregistered', position: '内置卡 2', name: '联通' }], busy: { probe: mode === 'busy' } };
      const o = makeView({
        confirmBox: async () => ok,
        rpcImpl: async ({ method }) => {
          if (method === 'probe_sims') { calls++; return { ok: mode !== 'deny', started: true }; }
          if (method === 'status') { count++; return { keys: { probe_running: count === 2, sim_cache: { checked_at: count, partial: false } } }; }
          if (method === 'summary') return { ...s, active: { card: mode === 'different' ? 3 : 1 }, ok: 1 };
          throw new Error('unexpected ' + method);
        }
      });
      o._sum = s;
      o.paint = () => { painted = true; };
      o.paintSims(s);
      assert(o._els.sims.innerHTML.includes('上次未注册') && o._els.sims.innerHTML.includes('重新检测'));
      await Promise.all([o.recheckCards(), o.recheckCards()]);
      assert(!o._busy.probe);
      if (!ok || mode === 'busy') assert.strictEqual(calls, 0);
      else if (mode === 'deny') assert(o._simMsg.includes('未接受'));
      else { assert.strictEqual(calls, 1); assert(painted && count === 3); assert(o._simMsg.includes(mode === 'different' ? '核对' : '已确认')); }
    }
    await scenario(false);
    for (const m of ['busy', 'deny', 'different', 'done']) await scenario(true, m);
    console.log('R01 recheckCards 5 scenarios passed');
  }

  // 3. R01: switchCard offers rollback button when dialled readback stays down
  {
    const o = makeView({
      SimCore: {
        isValidPhysicalReadback: () => true,
        slotForCard: () => 0,
        parseCardId: (v) => v,
        pollDataSimJob: async () => ({ state: 'done', ok: true }),
        verifyOutcomeSnapshot: async () => ({ verified: true }),
        isUncertainBackendError: () => false,
        simErrorMsg: () => 'err'
      },
      rpcImpl: async ({ method }) => {
        if (method === 'physical_sim_get') return { model: 'f50pro', logical_cards: [3, 1], active_card: 3 };
        if (method === 'data_sim_set') return { ok: true, id: 'job1' };
        if (method === 'summary') return { ok: 1, active: { card: 3, registered: false }, uplink: { wan_up: false, kind: 'wifi' }, cards: [{ card: 1, name: '测试卡 A', valid: true }, { card: 3, name: '测试卡 C', active: true, valid: true }] };
        return { ok: 1 };
      }
    });
    o._sum = {
      active: { card: 1, registered: true },
      uplink: { wan_up: true, kind: 'cell' },
      cards: [{ card: 1, name: '测试卡 A', position: '内置卡 1', active: true, valid: true }, { card: 3, name: '测试卡 C', position: '外置卡 2', valid: true, peer: 2 }]
    };
    o.paint = (fresh) => { o._sum = fresh; o.paintSims(fresh); };
    o.switchCard(3);
    await new Promise(r => setTimeout(r, 30));
    assert(o._simMsg.includes('尚未拨通'), o._simMsg);
    assert(o._els.sims.innerHTML.includes('返回上一张卡（测试卡 A）'), o._els.sims.innerHTML);
    console.log('R01 switchCard rollback button test passed');
  }

  // 4. R02 & R04: trend error never shows 0 B; dual-sensor thermal & daily/monthly quota chips
  {
    const o = makeView();
    o._sum = {
      ts: 1709251200,
      uptime: 100,
      temp: { board: 70, chip: 72, hottest: 72, level: 'hot', alert_src: 'board', alert_temp: 70 },
      uplink: { kind: 'cell', wan_up: true, mode: 'cell_first' },
      active: { card: 1, name: '测试卡 A', registered: true, bars: 3, network: '测试网 A', rat: '5G', quality: '良好' },
      cards: [{ card: 1, name: '测试卡 A', position: '内置卡 1', active: true, usage: { has_plan: true, daily_limit: 8e9, monthly_limit: 256e9, today_used: 9e9, cycle_used: 12e9, daily_over_limit: true, over_limit: false, quota_blocked: false } }]
    };
    o.paintHero(o._sum);
    assert(o._els.hero.innerHTML.includes('机身 70°C · 过热'));
    assert(o._els.hero.innerHTML.includes('今日用量已达限额 · 仅提醒'));
    o._trendCard = 1;
    o._trendData = { ok: 0, card: 1, error: 'ledger_unavailable' };
    o.paintTrend();
    assert(o._els.trend.innerHTML.includes('读取历史流量账本失败'));
    assert(!o._els.trend.innerHTML.includes('合计 <b>0 B</b>'), 'must not display fake 0 B on error');
    o._sum.day_key = '2024-03-01';
    o._trendData = { ok: 1, card: 1, days: [] };
    o.paintTrend();
    assert(o._els.trend.innerHTML.includes('用量未知') && !o._els.trend.innerHTML.includes('合计'));
    o._trendData.days = [{ date: '2024-02-29', total: 20 }, { date: '2024-03-01', total: 0 },
      { date: '2024-03-02', total: 400 }, { date: '2024-02-28', total: null }];
    o.paintTrend();
    assert(o._els.trend.innerHTML.includes('有记录的 2 天'));
    assert(o._els.trend.innerHTML.includes('日均 <b>10 B</b>'));
    assert(o._els.trend.innerHTML.includes('2024-03-01 0 B'));
    assert(!o._els.trend.innerHTML.includes('2024-03-02'));
    let resolveOld;
    const old = new Promise(resolve => { resolveOld = resolve; });
    const v = makeView({ rpcImpl: (_, cid) => cid === 1 ? old :
      Promise.resolve({ ok: 1, card: 2, day_key: '2024-03-01', days: [{date: '2024-02-29', total: 9}] }) });
    v._sum = { active: { card: 1 }, cards: [{card: 1}, {card: 2}] };
    v._trendCard = 1;
    const pending = v.readTrend(1);
    await v.selectTrendCard(2);
    resolveOld({ ok: 1, card: 1, days: [] });
    await pending;
    assert.strictEqual(v._trendCard, 2);
    assert(v._els.trend.innerHTML.includes('日均 <b>9 B</b>'));
    console.log('Step 18 trend device day, sparse series, known zero and stale response tests passed');
    console.log('R02 & R04 hero thermal/quota & trend ledger failure tests passed');
  }

  // 5. R03 & S06: checkHtml direct HTTPS veto, uplink display, 6 home cases, 7 camera cases, decoupled runCheck/runCameraCheck
  {
    const view = makeView();
    const real = exampleResult();
    const r = exampleResult();
    const html = () => view.checkHtml(r);
    assert(html().includes('回家通道</span><b>通') && html().includes('家庭服务</span><b>服务 6/6 页可用'));
    const h = r.channels.home;
    h.services = { ok: false, reason: 'partial', text: '服务 5/6 页可用 · 页面 拒绝访问 403' };
    assert(html().includes(h.services.text) && html().includes('回家通道</span><b>通'));
    h.channel = { ok: false, reason: 'dns', text: 'DNS 失败' };
    h.services = { ok: false, reason: 'skipped', text: '未检测 · DNS 失败' };
    assert(html().includes(h.services.text) && html().includes('回家通道</span><b>DNS 失败'));
    h.services.text = '<x>';
    assert(html().includes('&lt;x&gt;'));
    h.channel.reason = 'ok';
    assert(html().includes('回家通道</span><b>未验证'));
    r.channels.home = { ok: true, reason: 'ok' };
    assert((html().match(/未验证/g) || []).length >= 2);
    // R03 client-side veto
    const bad = {
      ok: 1, ts: 1709251200,
      uplink: { label: 'Wi-Fi 中继（Office）' },
      ping: { avg_ms: 10, jitter_ms: 1, loss_pct: 0, advice: '良好：适合视频会议' },
      channels: { direct: { ok: false, http_code: '000' }, home: { channel: { ok: true, reason: 'ok', text: '通' }, services: { ok: true, reason: 'ok', text: '服务 6/6 页可用' } } }
    };
    const badHtml = view.checkHtml(bad);
    assert(badHtml.includes('Wi-Fi 中继（Office）'));
    assert(badHtml.includes('公网直连</span><b>不通'));
    for (const [passed, label] of [[1, '仅 1/2 通过'], [0, '正文或传输异常']]) {
      const result = view.checkHtml({ ...bad, channels: { direct: { ok: false, http_code: '200', passed } } });
      assert(result.includes(label) && result.includes('不建议视频会议') && !result.includes('适合视频会议'));
    }
    assert(!badHtml.includes('适合视频会议') && badHtml.includes('不建议视频会议'));
    assert(!badHtml.includes('摄像头 A'), 'netcheck without camera must not show camera rows');
    // Camera compatibility & decoupling
    assert(real.camera.done && ['first', 'second'].every(k => view.checkHtml(real).includes(real.camera[k].text)));
    view._check = { ...real, camera: { id: 'active', done: false, first: { ok: false, reason: 'pending', text: '检测中…' }, second: real.camera.second } };
    view._cameraDeadline = Date.now() + 30000;
    view.updateCamera(real.camera);
    assert(!view._check.camera.done);
    view.paintMode({ uplink: { mode: 'cell_only' } });
    assert(view._els.mode.innerHTML.includes('data-act="camcheck" disabled') && view._els.mode.innerHTML.includes('检测中…'));
    view.updateCamera({ ...real.camera, id: 'active' });
    assert(view._check.camera.done);
    view._cam = { id: 'x', done: false, first: { reason: 'pending' }, second: real.camera.second };
    view._cameraDeadline = 0;
    view.updateCamera(null);
    assert(view._cam.done && view._cam.first.text === '连接超时' && view._cam.second.ok);
    const spoiled = { ...real, camera: { first: { ok: true, reason: 'ok', text: '假成功' }, second: { ok: false, reason: 'decode', text: '<x>' } } };
    assert(!view.checkHtml(spoiled).includes('假成功') && view.checkHtml(spoiled).includes('&lt;x&gt;'));
    assert(view.checkHtml({ ...real, camera: null }).includes('实际出口'));
    view.paintSvcs({ services: { tailscale: { running: true }, openclash: { enabled: true, running: false } } });
    assert(!view._els.svcs.innerHTML.includes('家庭服务可访问') && view._els.svcs.innerHTML.includes('已启用，进程未运行'));
    // Verify decoupled RPC calls
    const called = [];
    const dec = makeView({
      rpcImpl: async ({ method }) => {
        called.push(method);
        if (method === 'netcheck') return { ok: 1, ts: 1, ping: {}, channels: { direct: { ok: true } } };
        if (method === 'cameracheck') return { ok: 1, camera: { id: 'c1', done: true, ts: 1, first: real.camera.first, second: real.camera.second } };
        return { ok: 1 };
      }
    });
    dec._sum = { uplink: { mode: 'cell_only' } };
    dec.runCheck();
    await new Promise(r => setTimeout(r, 10));
    assert.deepStrictEqual(called, ['netcheck']);
    dec.runCameraCheck();
    await new Promise(r => setTimeout(r, 10));
    assert.deepStrictEqual(called, ['netcheck', 'cameracheck']);
    assert(dec._els.mode.innerHTML.includes('首帧 10.0 秒'));
    console.log('R03 & S06 web diagnostics + camera decoupling tests passed');
  }

  // 6. R05: wifi_only disconnected requires danger confirmation; unverified switch shows revert button
  {
    let confirms = [], rpcModes = [];
    const o = makeView({
      confirmBox: async (title, msg, opts) => { confirms.push({ title, opts }); return false; },
      rpcImpl: async ({ method }, mode) => { rpcModes.push({ method, mode }); return { ok: 1 }; }
    });
    o._sum = { uplink: { mode: 'cell_first', wifi: { ssid: 'Hotel', connected: false } } };
    o.setMode('wifi', false); // wifi_only while disconnected
    await new Promise(r => setTimeout(r, 10));
    assert.strictEqual(confirms.length, 1);
    assert.strictEqual(confirms[0].opts.danger, true);
    assert.strictEqual(rpcModes.length, 0, 'cancelled wifi_only must not invoke RPC');

    const o2 = makeView({
      confirmBox: async () => true,
      rpcImpl: async ({ method }) => {
        if (method === 'route_mode') return { ok: 1 };
        if (method === 'summary') return { ok: 1, uplink: { mode: 'wifi_only', kind: 'wifi', wifi: { ssid: 'Hotel', connected: false } } };
        return { ok: 1 };
      }
    });
    o2._sum = { uplink: { mode: 'cell_first', kind: 'cell', wan_up: true, wifi: { ssid: 'Hotel', connected: false } } };
    o2.paint = (f) => { o2._sum = f; o2.paintMode(f); };
    o2.setMode('wifi', false);
    await new Promise(r => setTimeout(r, 20));
    assert(o2._modeFallback && o2._modeFallback.mode === 'cell_first');
    assert(o2._els.mode.innerHTML.includes('切回上一模式'));
    for (const [mode, kind, cell_path, expected, level] of [
      ['wifi_first','cell',undefined,'回落到流量卡','warn'],
      ['cell_first','wifi','stalled','回落到 Wi-Fi 中继','warn'],
      ['wifi_only','cell','unknown','出口与模式不符','warn'],
      ['cell_only','cell','suspect','蜂窝传输待核实','warn'],
      ['cell_only','cell','stalled','蜂窝传输阻塞','warn'],
      ['cell_only','cell','recovering','正在恢复蜂窝传输','warn'],
      ['cell_only','cell',undefined,'蜂窝已拨号','success'],
      ['wifi_first','wifi','stalled','中继已连接','success'],
    ]) {
      const up = { mode, kind, cell_path, wan_up:true, wifi:{ ssid:'Hotel', connected:true } };
      const state = { ok:1, uplink:up, active:{ registered:true }, cards:[{ card:1, active:true, usage:{ has_plan:true } }] };
      const events = [];
      const view = makeView({
        rpcImpl: async ({method}) => method === 'summary' ? state : {ok:1},
        toast: (msg,options) => events.push([msg,options.type])
      });
      view.paint = fresh => { view._sum=fresh; view.paintHero(fresh); view.paintSims(fresh); view.paintMode(fresh); };
      view._sum = { uplink:{ ...up, mode:mode.startsWith('cell') ? 'wifi_first' : 'cell_first' } };
      view.setMode(mode.split('_')[0],mode.endsWith('_first'));
      await new Promise(r => setTimeout(r, 5));
      assert.strictEqual(events.length,1);
      assert.strictEqual(events[0][1],level);
      assert(events[0][0].includes(expected),events[0][0]);
      assert(view._els.hero.innerHTML.includes(expected));
      assert(!/正在上网|确认联网|已联网/.test(events[0][0] + view._els.hero.innerHTML));
      assert.strictEqual(!!view._modeFallback,level === 'warn');
      if (kind === 'wifi') assert(!view._els.sims.innerHTML.includes('阻塞') && !view._els.hero.innerHTML.includes('阻塞'));
      if (level === 'warn') {
        view.paintMode({ uplink:{...up, kind:mode.split('_')[0], cell_path:'unknown'} });
        assert(!view._modeFallback);
      }
    }
    console.log('R05 uplink switch confirmation, fallback, cellular stalls and revert tests passed');
  }

  {
    const up={ mode:'cell_first', kind:'cell', wan_up:true, cell_path:'stalled', wifi:{ssid:'Hotel',connected:false} };
    const fb={mode:'wifi_only',target:'cell_first',msg:'check'};
    let confirmation, fresh, submits=0, allow=false;
    const v=makeView({
      confirmBox:async (title,msg,opts)=>{confirmation=opts;return allow;},
      rpcImpl:async ({method})=>{
        if (method==='summary') return fresh;
        if (method==='route_mode') submits++;
        return {ok:1};
      }
    });
    v.paint = s => {v._sum=s; v.paintMode(s);};
    v._modeFallback=fb;
    v.paint({ok:1,uplink:up});
    await v.revertMode();
    assert(confirmation.danger && !submits, 'disconnected wifi_only revert requires explicit danger confirmation');
    allow=true;
    fresh={ok:1,uplink:{...up,mode:'cell_only'}};
    await v.revertMode();
    assert(!submits && !v._modeFallback, 'physical switch supersedes the old revert');
    v._modeFallback=fb;
    v.paint({ok:1,uplink:{...up,wifi:{ssid:'Hotel',connected:true}}});
    fresh={ok:1,uplink:up};
    await v.revertMode();
    assert(!submits && !confirmation.danger, 'association loss cancels the previous confirmation');
    v.paint({ok:1,uplink:{...up,mode:'wifi_first'}});
    assert(!v._modeFallback && !v._els.mode.innerHTML.includes('切回上一模式'));

    const initial={uptime:20,active:{card:3},uplink:{...up,cell_path:'unknown'}};
    for (const delta of [
      {uplink:up}, {active:{card:1}}, {uplink:{...initial.uplink,kind:'wifi'}},
      {uplink:{...initial.uplink,wifi:{ssid:'Hotel',connected:true}}},
      {uplink:{...initial.uplink,wifi:{ssid:'Other',connected:false}}}
    ]) {
      let complete;
      const view=makeView({rpcImpl:()=>new Promise(resolve=>{complete=resolve;})});
      for (const fn of ['paintHero','paintSims','paintDevs','paintSvcs','paintTrend']) view[fn]=()=>{};
      view.paint(initial);
      const pending=view.runCheck();
      view.paint({...initial,...delta});
      view.paint(initial); // even a round trip to the same state must invalidate the old result
      complete({ok:1,channels:{direct:{ok:true}}});
      await pending;
      assert(!view._check && !view._busy.check);
    }
    console.log('Step 22 stale mode reverts and late netcheck responses rejected');
  }

  // 7. paintDevs: stable sort trusted (me) -> guest, and .more class only when > 2 active devices
  {
    const o = makeView();
    o.paintDevs({
      wifi_ap: { ssid: 'F50', band: '5g' },
      clients: [
        { active: true, mac: testMac(1), owner: 'guest', name: 'GuestA', via: 'wifi' },
        { active: true, mac: testMac(2), owner: null, name: 'UnlabeledA', via: 'wifi' },
        { active: true, mac: testMac(3), owner: 'me', name: 'MeA', via: 'wifi' },
        { active: true, mac: testMac(4), owner: 'me', name: 'MeB', via: 'usb' },
        { active: false, mac: testMac(5), owner: 'me', name: 'Offline', via: 'usb' }
      ]
    });
    const h4 = o._els.devs.innerHTML;
    assert(h4.includes('class="fs-devs more"'), 'expected more class for 4 devices');
    assert(!h4.includes('Offline'));
    assert(h4.includes('>已信任<') && h4.includes('>访客<'), 'expected 已信任 and 访客 labels');
    assert(!h4.includes('>本人<') && !h4.includes('>未标记<'), 'must not render old 本人 / 未标记 labels');
    const idx = (s) => h4.indexOf(s);
    assert(idx('MeA') < idx('MeB') && idx('MeB') < idx('GuestA') && idx('MeB') < idx('UnlabeledA'), 'wrong trusted sort order');

    o.paintDevs({
      wifi_ap: { ssid: 'F50', band: '5g' },
      clients: [
        { active: true, mac: testMac(1), owner: 'guest', name: 'G1', via: 'wifi' },
        { active: true, mac: testMac(2), owner: 'me', name: 'M1', via: 'usb' }
      ]
    });
    const h2 = o._els.devs.innerHTML;
    assert(h2.includes('class="fs-devs"') && !h2.includes('fs-devs more'), 'no more class for 2 devices');
    assert(h2.indexOf('M1') < h2.indexOf('G1'));
    console.log('paintDevs sort & scroll threshold tests passed');
  }

  // 8. S02/S03: editDevice USB guard, guest->trusted one-step save, trusted->guest danger confirm, OpenClash copy
  {
    const prevDoc = global.document;
    let confirms = [];
    let rpcCalls = [];
    let pickIdx = 0;
    const mkBtn = (own) => ({
      own, disabled: false,
      classList: { toggle() {} },
      getAttribute: (k) => k === 'data-own' ? own : ''
    });
    const fakeDoc = {
      createElement: () => {
        const input = { value: 'Phone' };
        const ownWrap = {
          _handler: null,
          addEventListener: (ev, fn) => { ownWrap._handler = fn; }
        };
        const btns = [mkBtn('me'), mkBtn('guest')];
        return {
          className: '',
          innerHTML: '',
          querySelector: (sel) => sel === 'input' ? input : sel === '.fs-edit-own' ? ownWrap : null,
          querySelectorAll: () => btns,
          _ownWrap: ownWrap,
          _btns: btns
        };
      }
    };
    global.document = fakeDoc;
    try {
      const o = makeView({
        confirmBox: async (title, msg, opts) => {
          confirms.push({ title, msg, opts });
          if (pickIdx >= 0 && opts && opts.content && opts.content._ownWrap._handler) {
            opts.content._ownWrap._handler({ target: { closest: () => opts.content._btns[pickIdx] } });
          }
          return true;
        },
        rpcImpl: async ({ method }, ...args) => { rpcCalls.push({ method, args }); return { ok: 1 }; }
      });
      o.paint = () => {};
      o._sum = {
        clients: [
          { mac: testMac(1), name: 'HostUSB', via: 'usb', owner: 'me', ip: '192.0.2.12' },
          { mac: testMac(6), name: 'FamilyPhone', via: 'wifi', owner: 'guest', ip: '192.0.2.120' },
          { mac: testMac(7), name: 'OldTrusted', via: 'wifi', owner: 'me', ip: '192.0.2.121' }
        ],
        uplink: { mode: 'wifi_first' },
        services: { tailscale: { running: true }, openclash: { running: false, enabled: false } }
      };

      // USB device disables guest button
      pickIdx = 0;
      o.editDevice(testMac(1));
      await new Promise(r => setTimeout(r, 10));
      assert(confirms[0].opts.content.innerHTML.includes('已信任（自用 / 家人）'));
      assert(confirms[0].opts.content.innerHTML.includes('disabled title="USB 有线维护设备固定为已信任"'));
      assert(rpcCalls.some(c => c.method === 'device_set' && c.args[2] === 'keep'));
      pickIdx = -1; rpcCalls = []; confirms = [];
      o._sum.clients.push({ active:true, mac:'test-unknown', via:'unknown', name:'phone', owner:'guest' });
      o.editDevice('test-unknown');
      await new Promise(r=>setTimeout(r,10));
      assert(rpcCalls.some(c => c.method === 'device_set' && c.args[2] === 'keep'));
      o.paintDevs({...o._sum, policy_pending:true});
      assert(o.q('devs').innerHTML.includes('权限待核实'));
      assert(o.q('devs').innerHTML.includes('连接方式未知'));

      // Guest -> trusted is one-step save (no second confirm)
      confirms = []; rpcCalls = []; pickIdx = 0;
      o.editDevice(testMac(6));
      await new Promise(r => setTimeout(r, 10));
      assert.strictEqual(confirms.length, 1, 'promoting guest to trusted must be one-step');
      assert(rpcCalls.some(c => c.method === 'device_set' && c.args[2] === 'me'));

      // Trusted -> guest triggers danger confirm
      confirms = []; rpcCalls = []; pickIdx = 1;
      o.editDevice(testMac(7));
      await new Promise(r => setTimeout(r, 10));
      assert.strictEqual(confirms.length, 2, 'demoting trusted to guest must show extra confirm');
      assert(confirms[1].opts.danger === true);
      assert(rpcCalls.some(c => c.method === 'device_set' && c.args[2] === 'guest'));

      confirms = [];
      o.toggleService('openclash', true);
      await new Promise(r => setTimeout(r, 10));
      assert(confirms[0].msg.includes('已信任（自用 / 家人）'), 'OpenClash confirm copy must mention trusted whitelist');
      console.log('S02/S03 editDevice trusted whitelist & OpenClash copy tests passed');
    } finally {
      global.document = prevDoc;
    }
  }
})().catch((e) => { console.error(e); process.exit(1); });

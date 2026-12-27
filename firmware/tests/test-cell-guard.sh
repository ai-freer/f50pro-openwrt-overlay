#!/bin/sh
set -eu
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

node - <<'JS'
'use strict';
const assert = require('assert');
const fs = require('fs');
const path = require('path');

const src = fs.readFileSync('firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-cell-guard', 'utf8');
const js = src
  .replace(/^#!.*\n/, '')
  .replace(/^'use strict';\s*/m, '')
  .replace(/^import\s+.*?;$/gm, '')
  .replace(/for\s*\(\s*let\s+([a-zA-Z_]\w*)\s+in\s+([^)]+)\)/g, 'for (let $1 of __iter($2))');

const down = { up: false, pending: false, autostart: true, available: true };
const up = { ...down, up: true, l3_device: 'sipa_eth0', 'ipv4-address': [{ address: '192.0.2.1' }] };
const noResponse = Symbol('ubus unavailable');
function runOnce({ now, files, uciData, env = {}, wanStatus = down, mtimes = {}, onAction,
    sample, renewRc = 0, quotaRc = 0, roamingRc = 0, ifdownRc = 0, ifupRc = 0, locked = '', cfunReply = '+CFUN: 1\nOK\n' }) {
  const actions = [];
  const mem = { ...files };
  uciData = JSON.parse(JSON.stringify(uciData));
  const before = (action) => {
    actions.push(action);
    if (onAction) onAction(action, mem, uciData);
  };
  let samples = 0, wanReads = 0, lockCount = 0, quotaReads = 0, roamReads = 0, cfunReads = 0;
  // Collect lock evidence outside the daemon's exception handler.
  const criticalActions = [];
  const __iter = (x) => Array.isArray(x) ? x : (x && typeof x === 'object' ? Object.keys(x) : []);
  const type = (v) => v === null || v === undefined ? null : Array.isArray(v) ? 'array' : typeof v === 'number' ? (Number.isInteger(v) ? 'int' : 'double') : typeof v;
  const length = (v) => v == null ? 0 : (Array.isArray(v) || typeof v === 'string') ? v.length : Object.keys(v).length;
  const trim = (s) => String(s == null ? '' : s).trim();
  const index = (hay, needle) => Array.isArray(hay) ? hay.indexOf(needle) : String(hay == null ? '' : hay).indexOf(String(needle));
  const substr = (s, i, n) => String(s == null ? '' : s).slice(i, n === undefined ? undefined : i + n);
  const split = (s, sep) => String(s == null ? '' : s).split(sep);
  const join = (sep, arr) => arr.join(sep);
  const push = (arr, v) => arr.push(v);
  const match = (s, re) => { const m = String(s == null ? '' : s).match(re); return m ? Array.from(m) : null; };
  const replace = (s, re, rep) => String(s == null ? '' : s).replace(re, rep);
  const int = (v) => { const n = parseInt(v, 10); return Number.isNaN(n) ? 0 : Math.trunc(n); };
  const json = (s) => JSON.parse(s);
  const time = () => now;
  const sprintf = (fmt, ...args) => {
    let i = 0;
    return String(fmt).replace(/%%|%J|%d|%s/g, (t) => {
      if (t === '%%') return '%';
      const v = args[i++];
      if (t === '%J') return JSON.stringify(v);
      if (t === '%d') return String(Math.trunc(Number(v) || 0));
      return v == null ? '' : String(v);
    });
  };
  const exit = (code) => { const e = new Error('EXIT'); e.code = code || 0; throw e; };
  const getenv = (k) => Object.prototype.hasOwnProperty.call(env, k) ? env[k] : null;
  const system = (cmd) => {
    if (Array.isArray(cmd)) {
      const s = cmd.join(' ');
      before(s);
      if (s === 'ubus -t 3 call network.interface.wan renew') {
        criticalActions.push([s,lockCount]);
        return renewRc;
      }
      if (s === 'ifup wan' || s === 'ifdown wan') criticalActions.push([s,lockCount]);
      if (s === 'ifup wan') return ifupRc;
      if (s === 'ifdown wan') return ifdownRc;
      if (cmd[0] === '/usr/libexec/unisoc-modem/quota') return typeof quotaRc === 'function' ? quotaRc(quotaReads++) : quotaRc;
      if (cmd[0] === '/usr/libexec/unisoc-modem/roaming') return typeof roamingRc === 'function' ? roamingRc(roamReads++) : roamingRc;
      return 0;
    }
    if (!String(cmd).startsWith('logger ')) actions.push(String(cmd));
    return 0;
  };
  const fsMock = {
    readlink: () => '101',
    rename: (a,b) => { mem[b]=mem[a];delete mem[a];return true; },
    chmod: () => true,
    readfile: (p) => Object.prototype.hasOwnProperty.call(mem, p) ? mem[p] : null,
    writefile: (p, data) => { mem[p] = String(data); return String(data).length; },
    stat: (p) => Object.prototype.hasOwnProperty.call(mem, p) || p === '/usr/libexec/unisoc-modem/quota' ?
      { type: 'file', mtime: p in mtimes ? mtimes[p] : now } : null,
    open: (p, flags) => {
      const which = lockCount === 0 ? 'key' : 'sim';
      assert.strictEqual(p, which === 'key' ? '/run/f50pro-key-action.lock' : '/run/mu300/sim-control.lock');
      assert.strictEqual(flags, 'ae');
      let held = false;
      return {
        lock(mode) {
          assert.strictEqual(mode, 'xn');
          if (locked === which) return false;
          lockCount++; held = true; return true;
        },
        close() { if (held) lockCount--; held = false; },
      };
    },
    mkdir: () => true,
    unlink: (p) => { delete mem[p]; return true; },
    access: (p) => (sample !== undefined && p.endsWith('/f50pro-cell-sample')) || (p === '/usr/libexec/unisoc-modem/quota' || p === '/usr/libexec/unisoc-modem/roaming'),
    popen: (cmd) => {
      before('POPEN:' + cmd);
      if (cmd.includes('+SFUN=')) criticalActions.push([cmd,lockCount]);
      let out = '';
      if (cmd.includes('f50pro-cell-sample')) {
        const value=typeof sample==='function'?sample(samples++):sample;
        return { read:()=>value==='broken'?'bad':JSON.stringify(value),close:()=>value===noResponse?1:0 };
      }
      if (cmd.includes('network.interface.wan status')) {
        const value = typeof wanStatus === 'function' ? wanStatus(wanReads++) : wanStatus;
        if (value === noResponse) return { read: () => JSON.stringify(down), close: () => 1 };
        out = JSON.stringify(value);
      }
      else if (cmd.includes('+CFUN?')) {
        out = typeof cfunReply === 'function' ? cfunReply(cfunReads++) : cfunReply;
        if (out === noResponse) return { read: () => '+CFUN: 1', close: () => 1 };
      }
      else out = 'OK\n';
      return { read: () => out, close: () => 0 };
    },
  };
  const uciMock = {
    cursor: () => ({
      unload: () => {},
      get: (pkg, sec, opt) => (uciData[pkg] && uciData[pkg][sec] && uciData[pkg][sec][opt] !== undefined) ? uciData[pkg][sec][opt] : null,
    }),
  };
  const uloopMock = { init: () => {}, timer: () => {}, run: () => {} };
  const fn = new Function(
    'ARGV', 'fs', 'uci', 'uloop', 'getenv', 'system',
    '__iter', 'type', 'length', 'trim', 'index', 'substr', 'split', 'join', 'push', 'match', 'replace', 'int', 'json', 'time', 'sprintf', 'exit',
    js
  );
  try {
    fn(
      ['--once'], fsMock, uciMock, uloopMock, getenv, system,
      __iter, type, length, trim, index, substr, split, join, push, match, replace, int, json, time, sprintf, exit
    );
  } catch (e) {
    if (e.message !== 'EXIT') throw e;
  }
  for (const [action,count] of criticalActions) assert.strictEqual(count, 2, action + ' requires both mutexes');
  assert.strictEqual(lockCount, 0, 'must release both mutexes');
  return { actions, files: mem };
}

function baseFiles(extra = {}) {
  return {
    '/run/mu300-data-sim-actual': '0\n',
    '/run/mu300-registration/sim0.json': JSON.stringify({ slot: 0, state: 'ready' }),
    '/run/mu300-registration/sim-power0': '1',
    '/run/mu300-registration/slot0.json': JSON.stringify({ slot: 0, stat: 1, rat: 11 }),
    '/run/mu300-registration/slot0-nr.json': JSON.stringify({ slot: 0, stat: 1, rat: 11 }),
    '/etc/mu300/sim-radio': '1 1',
    '/etc/f50pro-data-mode': 'cell_first\n',
    ...extra,
  };
}

const baseUci = {
  unisoc_modem: { main: { data_sim: '0' } },
  network: { wan: { disabled: '0', auto: '1' } },
};
const fastEnv = { F50PRO_CG_FAST_SLEEP: '1', F50PRO_CG_PDP_STATE_FILE: '/run/f50pro-cell-guard-pdp.json' };

// Case 1: healthy wan (up=true, rat=11) -> zero recovery calls
{
  const r = runOnce({ now: 100, files: baseFiles(), uciData: baseUci, env: { ...fastEnv, F50PRO_CG_NOW: '100' }, wanStatus: { up: true } });
  assert.strictEqual(r.actions.length, 0, 'case1: healthy must issue zero actions');
  console.log('PASS case 1: healthy 5G wan performs zero recovery actions');
}

// Case 2: 3G legacy-RAT trap (rat=6, nr stat=4, dial failed, wan down) -> waits at 10s, recovers at 25s, respects 90s cooldown
{
  const files = baseFiles({
    '/run/mu300-registration/slot0.json': JSON.stringify({ slot: 0, stat: 1, rat: 6 }),
    '/run/mu300-registration/slot0-nr.json': JSON.stringify({ slot: 0, stat: 4, rat: null }),
    '/run/unisoc-apn-dial-0.json': JSON.stringify({ phase: 'failed' }),
  });
  const r0 = runOnce({ now: 100, files, uciData: baseUci, env: { ...fastEnv, F50PRO_CG_NOW: '100' } });
  assert(!r0.actions.some(a => a === 'ifdown wan'), 'case2a: t=0 must arm timer only');
  const r1 = runOnce({ now: 115, files: r0.files, uciData: baseUci, env: { ...fastEnv, F50PRO_CG_NOW: '115' } });
  assert(!r1.actions.some(a => a === 'ifdown wan'), 'case2b: t=15s (<20s) must wait');
  const r2 = runOnce({ now: 125, files: r1.files, uciData: baseUci, env: { ...fastEnv, F50PRO_CG_NOW: '125' } });
  assert(r2.actions.includes('ifdown wan'), 'case2c: t=25s must run ifdown wan');
  assert(r2.actions.some(a => a.includes('+SFUN=5')), 'case2c: must send SFUN=5');
  assert(r2.actions.some(a => a.includes('+SFUN=4')), 'case2c: must send SFUN=4');
  assert(r2.actions.includes('ifup wan'), 'case2c: must run ifup wan');
  assert(r2.files['/tmp/unisoc-modem/last-pdp-recovery.json'].includes('legacy_rat_6'), 'case2c: must record legacy_rat_6');
  const r3 = runOnce({ now: 160, files: r2.files, uciData: baseUci, env: { ...fastEnv, F50PRO_CG_NOW: '160' } });
  assert(!r3.actions.some(a => a === 'ifdown wan'), 'case2d: must respect 90s cooldown');
  console.log('PASS case 2: 3G legacy-RAT trap triggers SFUN 5->4 recovery at >=20s and respects cooldown');
}

// Case 3: 4G/5G repeated dial failure (rat=7, wan down) -> waits at 20s, triggers at 35s
{
  const files = baseFiles({
    '/run/mu300-registration/slot0.json': JSON.stringify({ slot: 0, stat: 1, rat: 7 }),
    '/run/mu300-registration/slot0-nr.json': JSON.stringify({ slot: 0, stat: 4, rat: null }),
    '/run/unisoc-apn-dial-0.json': JSON.stringify({ phase: 'failed' }),
  });
  const r0 = runOnce({ now: 200, files, uciData: baseUci, env: { ...fastEnv, F50PRO_CG_NOW: '200' } });
  const r1 = runOnce({ now: 225, files: r0.files, uciData: baseUci, env: { ...fastEnv, F50PRO_CG_NOW: '225' } });
  assert(!r1.actions.some(a => a === 'ifdown wan'), 'case3a: 4G pdp fail must wait until 30s');
  const r2 = runOnce({ now: 235, files: r1.files, uciData: baseUci, env: { ...fastEnv, F50PRO_CG_NOW: '235' } });
  assert(r2.actions.includes('ifdown wan') && r2.actions.includes('ifup wan'), 'case3b: must recover at >=30s');
  assert(r2.files['/tmp/unisoc-modem/last-pdp-recovery.json'].includes('pdp_attach_failed'), 'case3b: must record pdp_attach_failed');
  console.log('PASS case 3: 4G/5G repeated PDP failure triggers recovery at >=30s');
}

// Case 4: guardrails block recovery (wifi_only, busy switch-journal, quota=9, roaming=8)
{
  const stuck = {
    '/run/mu300-registration/slot0.json': JSON.stringify({ slot: 0, stat: 1, rat: 6 }),
    '/run/mu300-registration/slot0-nr.json': JSON.stringify({ slot: 0, stat: 4, rat: null }),
    '/run/unisoc-apn-dial-0.json': JSON.stringify({ phase: 'failed' }),
  };
  const pre = runOnce({ now: 100, files: baseFiles(stuck), uciData: baseUci, env: fastEnv });
  stuck[fastEnv.F50PRO_CG_PDP_STATE_FILE] = pre.files[fastEnv.F50PRO_CG_PDP_STATE_FILE];
  for (const [label, opts] of [
    ['wifi_only', { files: baseFiles({ ...stuck, '/etc/f50pro-data-mode': 'wifi_only\n' }) }],
    ['switch_journal', { files: baseFiles({ ...stuck, '/etc/unisoc-modem/cards/switch-journal.json': '{}' }) }],
    ['quota_exceeded', { files: baseFiles(stuck), quotaRc: 9 }],
    ['roaming_blocked', { files: baseFiles(stuck), roamingRc: 8 }],
  ]) {
    const r = runOnce({ now: 150, uciData: baseUci, env: { ...fastEnv, F50PRO_CG_NOW: '150' }, ...opts });
    assert(!r.actions.includes('ifdown wan'), 'case4:' + label + ' must block recovery');
  }
  console.log('PASS case 4: guardrails block PDP/RAT recovery (wifi_only, switch-journal, quota, roaming)');
}

// The upstream dial writer normally has phase only. Default mtime=now
// models a retry loop rewriting the marker, not a single old failure.
const dialPath = '/run/unisoc-apn-dial-0.json';
const recordPath = '/tmp/unisoc-modem/last-pdp-recovery.json';
const modePath = '/etc/f50pro-data-mode';
const stalled = baseFiles({ [dialPath]: JSON.stringify({ phase: 'failed' }) });
function tick(now, files, opts = {}) {
  return runOnce({ now, files, uciData: baseUci, env: { ...fastEnv, F50PRO_CG_NOW: String(now) }, ...opts });
}
const armed = tick(200, stalled).files;
function blocked(label, opts) {
  const r = tick(235, armed, opts);
  assert(!r.actions.includes('ifdown wan') && !r.actions.includes('ifup wan') &&
    !r.actions.some(a => a.includes('SFUN=')), label + ': must not perturb the current link');
  assert.strictEqual(JSON.parse(r.files[fastEnv.F50PRO_CG_PDP_STATE_FILE]).since, null, label);
}
for (const [name, wanStatus] of [
  ['failed ubus', noResponse], ['no status', null], ['missing up', { pending: false, autostart: true }],
  ['no pending', { up: false, autostart: true }], ['pending', { ...down, pending: true }],
  ['manual', { ...down, autostart: false }], ['unavailable', { ...down, available: false }],
  ['became healthy', n => n === 0 ? down : up], ['racing dial', n => n === 0 ? down : { ...down, pending: true }],
]) blocked(name, { wanStatus });
const interrupted = tick(225, armed, { wanStatus: noResponse });
assert(!tick(235, interrupted.files).actions.includes('ifdown wan'), 'unknown resets continuous stall evidence');
console.log('PASS case 5: unknown, pending or recovered WAN cannot trigger a reset');

for (const [name, opts] of [
  ['stale mtime', { mtimes: { [dialPath]: 200 } }], ['future mtime', { mtimes: { [dialPath]: 236 } }],
  ['no mtime', { mtimes: { [dialPath]: null } }], ['sim mutex busy', { locked: 'sim' }], ['key mutex busy', { locked: 'key' }],
  ['old record', { files: { ...armed, [dialPath]: JSON.stringify({ phase: 'failed', at: 1 }) } }],
  ['wrong slot', { files: { ...armed, [dialPath]: JSON.stringify({ phase: 'failed', slot: 1 }) } }],
  ['partial dial', { files: { ...armed, [dialPath]: '{' } }],
  ['connecting', { files: { ...armed, [dialPath]: JSON.stringify({ phase: 'connecting' }) } }],
  ['quota error', { quotaRc: 1 }], ['registration unknown', { roamingRc: 5 }],
]) blocked(name, opts);
for (const phase of ['queued', 'connected', 'connecting', 'quota_exceeded']) {
  const legacy = baseFiles({
    '/run/mu300-registration/slot0.json': JSON.stringify({ slot: 0, stat: 1, rat: 6 }),
    '/run/mu300-registration/slot0-nr.json': JSON.stringify({ slot: 0, stat: 4, rat: null }),
    [dialPath]: JSON.stringify({ phase })
  });
  const r = tick(235, tick(200, legacy).files);
  assert(!r.actions.includes('ifdown wan'), 'legacy guard must not override phase=' + phase);
}
console.log('PASS case 6: stale/mismatched failures, active dial and policy block RF action');

for (const [name, change] of [
  ['wifi_only', (m) => { m[modePath] = 'wifi_only'; }],
  ['manual down', (m) => { m['/run/mu300-mobile-data-manual-down'] = ''; }],
  ['SIM busy', (m) => { m['/run/unisoc-data-sim-switch'] = ''; }],
  ['slot', (m) => { m['/run/mu300-data-sim-actual'] = '1'; }],
  ['same slot, different card', (m, u) => { u.unisoc_modem.main.f50pro_card = '4'; }],
  ['disabled', (m, u) => { u.network.wan.disabled = '1'; }],
  ['auto=0', (m, u) => { u.network.wan.auto = '0'; }],
  ['radio off', (m) => { m['/etc/mu300/sim-radio'] = '0 1'; }],
]) {
  for (const during of ['ifdown wan','+SFUN=4']) {
    const r = tick(235, armed, { onAction(a, m, u) { if (a.includes(during)) change(m, u); } });
    assert(r.actions.some(a => a.includes(during)), 'must enter ' + during);
    assert(!r.actions.includes('ifup wan'), name + ' during ' + during + ' must block ifup');
    assert.strictEqual(JSON.parse(r.files[recordPath]).result, 'cancelled', name);
  }
}
console.log('PASS case 7: recheck intent and SIM identity after ifdown and RF work');

function checked(name, opts, expected) {
  const r = tick(235, armed, opts);
  const rec = JSON.parse(r.files[recordPath]);
  assert.strictEqual(rec.result, expected, name);
  assert.strictEqual(rec.ok, expected === 'wan_up', name);
  return r;
}
const stopped = checked('ifdown', { ifdownRc: 1 }, 'ifdown_failed');
assert(!stopped.actions.some(a => a.includes('SFUN=')) && !stopped.actions.includes('ifup wan'));
const noCfun = checked('CFUN', { cfunReply:'ERROR' }, 'rf_unconfirmed');
assert(!noCfun.actions.includes('ifup wan'));
const failed = checked('ifup', { ifupRc: 4 }, 'ifup_failed');
assert.strictEqual(JSON.parse(failed.files[recordPath]).ifup_rc, 4);
for (const final of [noResponse, down, { ...down, pending: true }, { up: true, pending: false },
  { ...up, 'ipv4-address': [{}] }, { ...up, 'ipv4-address': 'invalid' }]) {
  checked('unconfirmed', { wanStatus: n => n < 4 ? down : final }, 'unconfirmed');
}
const success = checked('WAN up with L3', { wanStatus: n => n < 4 ? down : up }, 'wan_up');
assert(success.actions.includes('ifup wan'));
assert(!tick(280, success.files).actions.includes('ifdown wan'), 'recovery cooldown');
console.log('PASS case 8: command failures and missing WAN readback are not success');

for (const opts of [{ quotaRc: n => n === 2 ? 9 : 0 }, { roamingRc: n => n === 2 ? 8 : 0 }]) {
  const r = checked('policy changed', opts, 'policy_blocked');
  assert(r.actions.some(a => a.includes('SFUN=4')));
  assert(!r.actions.includes('ifup wan'));
}
checked('temporary registration loss', { roamingRc: n => n === 2 ? 5 : 0,
  wanStatus: n => n < 4 ? down : { ...up, 'ipv4-address': [], 'ipv6-address': [{address:'2001:db8::1'}] } }, 'wan_up');
for (const mid of [up, noResponse, { ...down, pending: true }]) {
  const r = checked('WAN changed during RF work', { wanStatus: n => n < 3 ? down : mid }, 'cancelled');
  assert(!r.actions.includes('ifup wan'));
}
checked('changed after ifup', { wanStatus: n => n < 4 ? down : up,
  onAction(a, m) { if (a === 'ifup wan') m[modePath] = 'wifi_only'; } }, 'superseded');
console.log('PASS case 9: final quota, roaming, WAN and mode rechecks gate ifup and reporting');

// A fresh dial rejection does not make an old 3G registration current.
const epsPath = '/run/mu300-registration/slot0.json';
const staleLegacy = { ...stalled,
  [epsPath]: JSON.stringify({slot:0,stat:1,rat:6}),
  '/run/mu300-registration/slot0-nr.json': JSON.stringify({slot:0,stat:4,rat:null}) };
const staleEps = { mtimes: { [epsPath]: 155 } };
const at20 = tick(220, tick(200, staleLegacy, staleEps).files, staleEps);
assert(!at20.actions.includes('ifdown wan'), 'cannot apply a 20s threshold to stale EPS');
const at30 = tick(230, at20.files, staleEps);
assert(at30.actions.includes('ifdown wan'));
assert.strictEqual(JSON.parse(at30.files[recordPath]).reason, 'pdp_attach_failed');
console.log('PASS case 10: fresh PDP failure with stale EPS keeps its own 30s threshold');

const rfLevels = r => r.actions.filter(a => a.includes('SFUN=')).map(a => a.match(/SFUN=(\d+)/)[1]);
for (const opts of [
  { wanStatus: n => n < 3 ? down : up, quotaRc: n => n >= 2 ? 9 : 0 },
  ...[up, { ...down, pending:true }, noResponse, {}].map(w => ({ wanStatus: n => n < 3 ? down : w })),
  { quotaRc: n => n >= 2 ? 9 : 0 }, { roamingRc: n => n >= 2 ? 8 : 0 },
  { onAction(a,m) { if (a.includes('CFUN?')) m['/run/unisoc-data-sim-switch'] = ''; } },
  { onAction(a,m) { if (a.includes('CFUN?')) m[modePath] = 'wifi_only'; } },
  { onAction(a,m) { if (a.includes('CFUN?')) delete m['/run/mu300-registration/sim-power0']; } },
]) {
  for (const cfunReply of ['ERROR',noResponse]) {
    const r = checked('CFUN fallback no longer permitted', { ...opts, cfunReply }, 'cancelled');
    assert.deepStrictEqual(rfLevels(r), ['5','4']);
    assert(!r.actions.includes('ifup wan'));
  }
}
const fallback = checked('fallback still allowed', { cfunReply:n => n ? '+CFUN: 1\nOK\n' : noResponse,
  wanStatus:n => n < 5 ? down : up }, 'wan_up');
assert.deepStrictEqual(rfLevels(fallback), ['5','4','2','4']);
assert.strictEqual(fallback.actions.filter(a => a === 'ifup wan').length, 1);
console.log('PASS case 11: CFUN errors cannot bypass RF fallback gates');

for (const level of ['5','2']) {
  for (const [label, change, restore] of [
    ['card', (m,u) => { u.unisoc_modem.main.f50pro_card = '4'; }, false],
    ['route', (m,u) => { u.unisoc_modem.main.f50pro_route0 = '3'; }, false],
    ['slot', m => { m['/run/mu300-data-sim-actual'] = '1'; }, false],
    ['radio off', m => { m['/etc/mu300/sim-radio'] = '0 1'; }, false],
    ['wifi only', m => { m[modePath] = 'wifi_only'; }, true],
    ['manual down', m => { m['/run/mu300-mobile-data-manual-down'] = ''; }, true],
  ]) {
    const r = checked(label, { cfunReply:'ERROR', onAction(a,m,u) {
      if (a.includes('+SFUN=' + level)) change(m,u);
    } }, 'cancelled');
    const expected = level === '5' ? ['5'] : ['5','4','2'];
    if (restore) expected.push('4');
    assert.deepStrictEqual(rfLevels(r), expected, label);
    assert(!r.actions.includes('ifup wan'));
  }
}
console.log('PASS case 12: paired RF restore must still target the same enabled physical card');
// A stopped WAN is rechecked by key-dispatch standby-guard (uplink case 10).
// No second RF cycle and no competing ifup from this daemon.
for (const prev of [noCfun, failed, checked('wrong RF mode', {cfunReply:'+CFUN: 10'}, 'rf_unconfirmed'),
  checked('RF reply with error', {cfunReply:'+CFUN: 1\nERROR'}, 'rf_unconfirmed')]) {
  const held = { ...down, autostart: false };
  const waited = tick(340, prev.files, {wanStatus:held});
  const next = tick(380, waited.files, {wanStatus:held});
  for (const r of [waited,next]) {
    assert.deepStrictEqual(rfLevels(r), []);
    assert(!r.actions.includes('ifdown wan') && !r.actions.includes('ifup wan'));
  }
}
console.log('PASS case 13: no competing recovery on stopped WAN after cooldown');
// Recover a stuck transmit queue without cycling an active bearer.
const pathFile='/run/f50pro-cell-path.json';
const renew='ubus -t 3 call network.interface.wan renew';
const identity={...baseUci,unisoc_modem:{main:{data_sim:'0',f50pro_card:'3',f50pro_route0:'3'}}};
const q={ok:true,primary:true,dev:'sipa_eth0',ifindex:6,tx:100,rx:100,drops:300,qlen:40,flow:true};
function observe(t,files=baseFiles(),change={},options={}) {
  const r=tick(t,files,{uciData:identity,wanStatus:up,sample:{...q,...change},...options});
  assert(!r.actions.some(a=>a.includes('SFUN=')||a==='ifup wan'||a==='ifdown wan'),'no disruptive recovery on active WAN');
  r.state=JSON.parse(r.files[pathFile]||'{}').state;
  r.requested=r.actions.includes(renew);
  return r;
}
const one=observe(100);
assert.strictEqual(one.state,'unknown');
const two=observe(110,one.files);
assert.strictEqual(two.state,'suspect');
const three=observe(120,two.files);
assert(three.requested && three.state==='recovering');
const four=observe(130,three.files);
assert(!four.requested && four.state==='stalled','acknowledgment must not report success');
const flushed=observe(130,three.files,{qlen:0,flow:false});
assert(flushed.state==='stalled' && !flushed.requested,'queue flush alone cannot clear failed TX');
assert(four.actions.every(a=>!a.includes('quota check')),'no policy calls while cooling down');
assert(!observe(120,{...two.files,'/run/f50pro-cell-renew':'broken'}).requested);
const cleared=observe(140,four.files,{tx:101,qlen:0,flow:false});
assert.strictEqual(cleared.state,'unknown');
const reject=observe(120,two.files,{},{renewRc:1});
assert(reject.requested && reject.state==='stalled');
assert(!observe(130,reject.files).requested);
let cycle=three;
for(let t=130;t<=420;t+=10) {
  cycle=observe(t,cycle.files);
  assert.strictEqual(cycle.requested,t===420,'renew rate limit');
}
console.log('PASS case 14: continuous queue stall, bounded renew, no false recovery');

for (const attrs of [{qlen:0},{qlen:null},{drops:null},{ifindex:9},{tx:99},{rx:1},{drops:100},
    {ok:false},{primary:false},{dev:'sipa_eth1'},{flow:false},{tx:101},{tx:'100'}]) {
  const r=observe(120,two.files,attrs);
  assert(!r.requested && !['stalled','recovering'].includes(r.state),JSON.stringify(attrs));
}
for (const opts of [{wanStatus:{...up,pending:true}},{wanStatus:{...up,autostart:false}},
  {wanStatus:{...up,available:false}},{wanStatus:{...up,l3_device:'unexpected path'}},
  {wanStatus:noResponse},{sample:noResponse},{sample:null},{sample:'broken'}]) {
  const r=observe(120,two.files,{},opts);
  assert(!r.requested && !r.state);
}
let idle=observe(100,baseFiles(),{qlen:0,flow:false});
for (let t=110;t<=150;t+=10) {
  idle=observe(t,idle.files,{qlen:0,flow:t===120,tx:100,errors:t});
  assert(!idle.requested && idle.state==='unknown');
}
for(const t of [75,110,115,127,180]) assert(!observe(t,two.files).requested);
let drop=observe(110,one.files,{tx:104,drops:400,flow:false});
drop=observe(120,drop.files,{tx:109,drops:600,flow:false});
assert(drop.state==='stalled' && !drop.requested,'high loss with progress must warn, not redial');
let mixed=two;
for (let n=1;n<=4;n++) {
  mixed=observe(110+10*n,mixed.files,{tx:100+Math.ceil(n/2),drops:300+500*n});
  assert(!mixed.requested && mixed.state==='stalled');
}
const incomplete=observe(120,two.files,{flow:null});
assert(!incomplete.requested && incomplete.state==='suspect');
console.log('PASS case 15: idle, transient flow control, stale samples, missing counters and congestion');

for(const opts of [{locked:'sim'},{locked:'key'},{quotaRc:9},{roamingRc:8},
  {wanStatus:n=>n===0?up:down}, {sample:n=>n===0?q:{...q,primary:false}},
  {sample:n=>n===0?q:{...q,tx:105}}, {sample:n=>n===0?q:{...q,ifindex:23}},
  {onAction(a,m){if(a.includes('roaming check'))m[modePath]='wifi_only';}},
  {onAction(a,m){if(a.includes('roaming check'))m['/run/mu300-mobile-data-manual-down']='';}},
  {onAction(a,m,u){if(a.includes('quota check'))u.unisoc_modem.main.f50pro_card='2';}}])
  assert(!observe(120,two.files,{},opts).requested);
for (const change of [{[modePath]:'wifi_only'},{'/run/f50pro-uplink-gen':'4'},
    {'/run/mu300-mobile-data-manual-down':''},{'/run/unisoc-data-sim-switch':''},
    {'/run/mu300-data-sim-actual':'1'},{'/etc/mu300/sim-radio':'0 1'}])
  assert(!observe(120,{...two.files,...change}).requested);
console.log('PASS case 16: same interface and SIM, mode, policy and dual locks rechecked');
// An LTE-only service area is a normal operating condition. Even a large
// historical drop total, minor loss and a resource wake are not an outage.
const lte=baseFiles({
 '/run/mu300-registration/slot0.json':JSON.stringify({slot:0,stat:1,rat:7}),
 '/run/mu300-registration/slot0-nr.json':JSON.stringify({slot:0,stat:4}),
 [dialPath]:JSON.stringify({phase:'connected'})
});
let live=lte;
for (let i=0;i<10;i++) {
 const normal=observe(300+i*10,live,{tx:100+i*100,rx:100+i*30,qlen:i%2,flow:i%2===1,drops:250000+i});
 assert(!normal.requested && normal.state==='unknown');
 live=normal.files;
}
console.log('PASS case 17: LTE-only link with progress is not a stalled bearer');
console.log('ALL CELL-GUARD TESTS PASSED (17/17)');
JS

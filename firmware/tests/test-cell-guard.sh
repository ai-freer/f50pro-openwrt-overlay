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

function runOnce({ now, files, uciData, env = {}, wanStatus = { up: false }, quotaRc = 0, roamingRc = 0, lockedPaths = [], cfunReply = '+CFUN: 1\nOK\n' }) {
  const actions = [];
  const mem = { ...files };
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
      actions.push(s);
      if (cmd[0] === '/usr/libexec/unisoc-modem/quota') return quotaRc;
      if (cmd[0] === '/usr/libexec/unisoc-modem/roaming') return roamingRc;
      return 0;
    }
    if (!String(cmd).startsWith('logger ')) actions.push(String(cmd));
    return 0;
  };
  const fsMock = {
    readfile: (p) => Object.prototype.hasOwnProperty.call(mem, p) ? mem[p] : null,
    writefile: (p, data) => { mem[p] = String(data); return String(data).length; },
    stat: (p) => Object.prototype.hasOwnProperty.call(mem, p) ? { type: 'file' } : null,
    mkdir: () => true,
    unlink: (p) => { delete mem[p]; return true; },
    open: (p) => ({ lock: () => !lockedPaths.includes(p), close: () => true }),
    access: (p) => (p === '/usr/libexec/unisoc-modem/quota' || p === '/usr/libexec/unisoc-modem/roaming'),
    popen: (cmd) => {
      actions.push('POPEN:' + cmd);
      let out = '';
      if (cmd.includes('network.interface.wan status')) out = JSON.stringify(wanStatus);
      else if (cmd.includes('+CFUN?')) out = cfunReply;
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
    '/run/f50pro-cell-guard-pdp.json': JSON.stringify({ slot: '0', since: 100, cooldown_until: null }),
  };
  for (const [label, opts] of [
    ['wifi_only', { files: baseFiles({ ...stuck, '/etc/f50pro-data-mode': 'wifi_only\n' }) }],
    ['switch_journal', { files: baseFiles({ ...stuck, '/etc/unisoc-modem/cards/switch-journal.json': '{}' }) }],
    ['quota_exceeded', { files: baseFiles(stuck), quotaRc: 9 }],
    ['roaming_blocked', { files: baseFiles(stuck), roamingRc: 8 }],
    ['key_lock_busy', { files: baseFiles(stuck), lockedPaths: ['/run/f50pro-key-action.lock'] }],
    ['sim_lock_busy', { files: baseFiles(stuck), lockedPaths: ['/run/mu300/sim-control.lock'] }],
  ]) {
    const r = runOnce({ now: 150, uciData: baseUci, env: { ...fastEnv, F50PRO_CG_NOW: '150' }, ...opts });
    assert(!r.actions.includes('ifdown wan'), 'case4:' + label + ' must block recovery');
  }
  console.log('PASS case 4: guardrails block PDP/RAT recovery (wifi_only, switch-journal, quota, roaming, key/sim locks)');
}

console.log('ALL CELL-GUARD TESTS PASSED (4/4)');
JS

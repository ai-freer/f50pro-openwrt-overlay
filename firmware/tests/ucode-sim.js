'use strict';
// Lightweight ucode-to-JS adapter strictly for offline unit tests against the
// actual ucode scripts in firmware/etc/f50pro-local/files/.
// Never connects to any device or executes real system commands.
const fs = require('fs');

function ucodeToJs(src) {
  let s = src
    .replace(/^#!.*\n/, '')
    .replace(/^'use strict';\s*/m, '')
    .replace(/^import\s+.*?;$/gm, '')
    // Convert ucode `for (let x in expr)` over arrays (not plain objects) carefully:
    // we provide __in(x) helper and handle `for (let k, v in obj)` too.
    .replace(/for\s*\(\s*let\s+([a-zA-Z_]\w*)\s*,\s*([a-zA-Z_]\w*)\s+in\s+([^)]+)\)/g,
      'for (let [$1, $2] of __entries($3))')
    .replace(/for\s*\(\s*let\s+([a-zA-Z_]\w*)\s+in\s+([^)]+)\)/g,
      'for (let $1 of __iter($2))')
    // Replace ucode sprintf('%J', ...) calls via runtime helper
    ;
  return s;
}

function makeBuiltins(env) {
  const __iter = (x) => Array.isArray(x) ? x : (x && typeof x === 'object' ? Object.keys(x) : []);
  const __entries = (x) => (x && typeof x === 'object') ? Object.entries(x) : [];
  const type = (v) => {
    if (v === null || v === undefined) return null;
    if (Array.isArray(v)) return 'array';
    if (typeof v === 'number') return Number.isInteger(v) ? 'int' : 'double';
    return typeof v;
  };
  const length = (v) => (v == null) ? 0 : (Array.isArray(v) || typeof v === 'string') ? v.length : Object.keys(v).length;
  const trim = (s) => String(s == null ? '' : s).trim();
  const lc = (s) => String(s == null ? '' : s).toLowerCase();
  const uc = (s) => String(s == null ? '' : s).toUpperCase();
  const substr = (s, i, n) => {
    s = String(s == null ? '' : s);
    return n === undefined ? s.slice(i) : s.slice(i, i + n);
  };
  const split = (s, sep) => String(s == null ? '' : s).split(sep);
  const join = (sep, arr) => arr.join(sep);
  const slice = (arr, a, b) => arr.slice(a, b);
  const keys = (o) => o ? Object.keys(o) : [];
  const push = (arr, v) => arr.push(v);
  const sort = (arr, fn) => fn ? [...arr].sort(fn) : [...arr].sort();
  const index = (hay, needle) => {
    if (Array.isArray(hay)) return hay.indexOf(needle);
    return String(hay == null ? '' : hay).indexOf(String(needle));
  };
  const match = (str, re) => {
    const s = String(str == null ? '' : str);
    if (re instanceof RegExp && re.global) {
      const m = s.match(re);
      return m ? [...m] : null;
    }
    const m = s.match(re);
    return m ? Array.from(m) : null;
  };
  const replace = (str, re, rep) => String(str == null ? '' : str).replace(re, rep);
  const int = (v) => {
    const n = parseInt(v, 10);
    return Number.isNaN(n) ? 0 : Math.trunc(Number(v) === n ? n : n);
  };
  const ord = (s, i) => String(s).charCodeAt(i || 0);
  const chr = (c) => String.fromCharCode(c);
  const json = (s) => JSON.parse(s);
  const sprintf = (fmt, ...args) => {
    let i = 0;
    return String(fmt).replace(/%%|%J|%0(\d+)d|%d|%s/g, (tok, w) => {
      if (tok === '%%') return '%';
      const v = args[i++];
      if (tok === '%J') return JSON.stringify(v);
      if (tok === '%s') return v == null ? '' : String(v);
      if (tok === '%d') return String(Math.trunc(Number(v) || 0));
      if (w) return String(Math.trunc(Number(v) || 0)).padStart(Number(w), '0');
      return tok;
    });
  };
  const print = (s) => env.out.push(String(s));
  const printf = (fmt, ...args) => env.out.push(sprintf(fmt, ...args));
  const time = () => env.now;
  const localtime = (ts) => {
    const d = new Date(ts * 1000);
    return { year: d.getUTCFullYear(), mon: d.getUTCMonth() + 1, mday: d.getUTCDate() };
  };
  const exit = (code) => { const e = new Error('EXIT:' + (code || 0)); e.exitCode = code || 0; throw e; };
  return {
    __iter, __entries, type, length, trim, lc, uc, substr, split, join, slice,
    keys, push, sort, index, match, replace, int, ord, chr, json, sprintf,
    print, printf, time, localtime, exit
  };
}

function runUcode(filePath, { argv = [], stdin = '', fsMock, ubusMock, uciMock, coreMock, now = 1709251200 }) {
  const raw = fs.readFileSync(filePath, 'utf8');
  const code = ucodeToJs(raw);
  const env = { out: [], now };
  const b = makeBuiltins(env);
  const fn = new Function(
    'ARGV', 'fs', 'ubus', 'uci', 'core',
    ...Object.keys(b),
    code
  );
  let exitCode = 0;
  try {
    fn(
      argv,
      { ...fsMock, stdin: { read: () => stdin } },
      ubusMock,
      uciMock,
      coreMock,
      ...Object.values(b)
    );
  } catch (e) {
    if (e && typeof e.exitCode === 'number') exitCode = e.exitCode;
    else throw e;
  }
  return { exitCode, stdout: env.out.join('') };
}

module.exports = { runUcode };

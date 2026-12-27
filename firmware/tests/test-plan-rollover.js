'use strict';
// Run the same memory-only fixture under the offline adapter, or emit it
// for ucode on the device with --fixture. All I/O and subprocesses are mocked.
const fs = require('fs'), path = require('path'), os = require('os');
const { runUcode } = require('./ucode-sim');
const source = fs.readFileSync(path.join(__dirname, '../etc/f50pro-local/files/opt/mu300/bin/f50pro-plan-rollover'), 'utf8')
  .replace(/^#!.*$|^import .*$/gm, '')
  .replace(/\b(fs|ubus|core)\./g, 'stub_$1.')
  .replace(/\b(system|getenv|print)\(/g, 'stub_$1(');
const fixture = String.raw`
'use strict';
function check(x, msg) { if (!x) die(msg); }
let tests = 0;
function probe(name, success, expectedSets) {
    let request = '/test/pending';
    let dir = '/etc/unisoc-modem/cards/';
    let poolfile = dir + 'pools/builtin_pool.json';
    let wanted = { monthly_gb: 256, daily_gb: 8, auto_cutoff: false };
    let old = { monthly_gb: 100 };
    let config = name == 'retry' ? wanted : old;
    let logical = name == 'detached' ? [3, 4] : name == 'current' ? [3, 1] : [2, 1];
    let hw = { logical_cards: logical, active_card: logical[0], ready: name != 'not-ready' };
    let slot = name == 'current' ? '1' : '0';
    let files = {};
    files[request] = sprintf('%J', { activate_on:'2024-01-01', pool:'builtin_pool', config:wanted });
    files[poolfile] = sprintf('%J', {version:1, config:old, days:{d:42}, months:{}, revision:3});
    files[dir + 'meta.json'] = sprintf('%J', {
        slot_cards: {'0':name == 'mismatch' ? '3' : '' + logical[0], '1':'' + logical[1]},
        pool_map: {'1':'builtin_pool','2':'builtin_pool','3':'card3','4':'card4'}
    });
    if (name == 'switch') files['/run/unisoc-data-sim-switch'] = '1';
    if (name == 'recovery') files[dir + 'switch-journal.json'] = '1';
    if (name == 'paused') files['/run/f50pro-card-profile.stopped'] = '1';
    let sets = 0, locked = false, synced = false;
    let stub_core = {config: (v) => v};
    function stub_getenv(key) {
        if (key == 'F50PRO_PLAN_PENDING_FILE') return request;
        return key == 'F50PRO_PLAN_NOW' ? '1800000000' : null;
    }
    function stub_print(msg) {}
    function stub_system(args) { check(args[0] == 'logger','unexpected command'); }
    let stub_fs = {
        readfile: (p) => files[p] ?? null,
        stat: (p) => files[p] != null,
        open: (p, mode) => {
            check(p == '/run/mu300/sim-control.lock' && mode == 'ae','wrong lock');
            return {lock: (op) => {
                locked = op == 'xn' && name != 'busy';
                return locked;
            }, close: () => { locked = false; }};
        },
        unlink: (p) => { check(locked,'unlink outside lock');delete files[p]; return true; },
        writefile: (p,d) => { check(locked,'write outside lock'); files[p] = d; return length(d); },
        chmod: () => true,
        rename: (p,q) => { files[q] = files[p];delete files[p];return true; },
        popen: (cmd) => {
            check(locked, 'helper outside lock');
            let out = '', rc = 0;
            if (index(cmd, 'physical-sim status') >= 0) out = sprintf('%J', hw);
            else if (index(cmd, 'profile owner') >= 0) out = name == 'owner' ? '1' : slot;
            else if (index(cmd, 'sync-slot ' + slot) >= 0) {
                synced = true;
                if (name == 'sync-fail') rc = 1;
                else if (name != 'stale-pool') {
                    let pool = json(files[poolfile]);
                    pool.config = config;
                    files[poolfile] = sprintf('%J',pool);
                }
                if (name == 'new-request') files[request] = 'new';
                if (name == 'changed') hw.active_card = 1;
            } else die('unexpected helper');
            return { read: () => out, close: () => rc };
        }
    };
    let stub_ubus = {connect: () => ({
        disconnect: () => {},
        call: (obj,method,args) => {
            check(locked && obj == 'unisoc.traffic' && args.slot == int(slot),'incorrect write target');
            if (method == 'get') return {config:config,status:{storage_error:name == 'storage'}};
            check(method == 'set','unexpected method');
            sets++;
            if (name != 'stale-slot') config = json(args.payload);
            return {ok:name == 'set-fail' ? 0 : 1};
        }
    })};
    function execute() {
` + source + String.raw`
    }
    let passed = true;
    try { execute(); } catch (e) { passed = false; }
    check(passed == success && sets == expectedSets, 'unexpected result: ' + name);
    check((files[request] == null) == success, 'pending: ' + name);
    let finaldb = json(files[poolfile]);
    check(finaldb.days.d == 42, 'lost usage: ' + name);
    if (success) {
        check(!locked && finaldb.config.monthly_gb == 256, 'plan missing: ' + name);
        check(synced == (name != 'detached'), 'sync path: ' + name);
    }
    tests++;
}
probe('shared', true, 1);
probe('current', true, 1);
probe('detached', true, 0);
probe('retry', true, 0);
for (let n in ['busy','switch','recovery','paused','not-ready','mismatch','owner','storage']) probe(n,false,0);
for (let n in ['stale-slot','set-fail','sync-fail','stale-pool','changed','new-request']) probe(n,false,1);
print('plan rollover cases passed: ' + tests + '\n');
`;
if (process.argv.includes('--fixture')) process.stdout.write(fixture);
else {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'f50-plan-'));
  const file = path.join(dir, 'fixture.uc');
  try {
    fs.writeFileSync(file, fixture);
    global.die = msg => { throw new Error(msg); };
    const result = runUcode(file, {});
    if (result.exitCode || !result.stdout.includes('cases passed: 18')) throw Error('Incomplete rollover tests');
    process.stdout.write(result.stdout);
  } finally {
    delete global.die;
    fs.unlinkSync(file);
    fs.rmdirSync(dir);
  }
}

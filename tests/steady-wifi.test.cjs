const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const { SteadyWifi, sudoersLine, installScript, appleScript, RULE_FILE } = require('../dist/electron/steady-wifi.js');

test('the rule allows exactly the two commands, and refuses odd user names', () => {
  assert.equal(sudoersLine('toshan'), 'toshan ALL=(root) NOPASSWD: /sbin/ifconfig awdl0 down, /sbin/ifconfig awdl0 up');
  assert.equal(sudoersLine("a'b"), null);
  assert.equal(sudoersLine('a b'), null);
  assert.equal(sudoersLine('ALL, x'), null);
  assert.equal(sudoersLine(''), null);
});

test('sudo itself accepts the rule', { skip: process.platform !== 'darwin' }, () => {
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'warp-rule-')), 'rule');
  fs.writeFileSync(file, sudoersLine(os.userInfo().username) + '\n');
  execFileSync('/usr/sbin/visudo', ['-cf', file]);
});

test('the install script checks the rule before it lands, and survives AppleScript quoting', () => {
  const script = installScript(sudoersLine('toshan'));
  assert.ok(script.indexOf('visudo -cf') < script.indexOf('/bin/mv'));
  assert.ok(script.endsWith(RULE_FILE));
  const apple = appleScript('echo "a\\b"', 'Say "hi"');
  assert.equal(apple, 'do shell script "echo \\"a\\\\b\\"" with prompt "Say \\"hi\\"" with administrator privileges');
});

function fake({ allowed = true, active = true } = {}) {
  const calls = [];
  const state = { active };
  const exec = async (file, args) => {
    calls.push([path.basename(file), ...args].join(' '));
    if (file === '/sbin/ifconfig') return { code: 0, out: `awdl0: flags=1\n\tstatus: ${state.active ? 'active' : 'inactive'}\n` };
    if (file === '/usr/bin/sudo') { state.active = args[args.length - 1] === 'up'; return { code: 0, out: '' }; }
    return { code: 1, out: '' };
  };
  const wifi = new SteadyWifi(() => {}, exec, 'darwin', () => allowed);
  return { wifi, calls, state };
}
const settle = () => new Promise((resolve) => setTimeout(resolve, 20));

test('takes the link down for a session and puts it back afterwards', async () => {
  const { wifi, calls, state } = fake();
  wifi.start();
  await settle();
  assert.equal(state.active, false);
  assert.ok(calls.includes('sudo -n /sbin/ifconfig awdl0 down'));
  await wifi.stop();
  assert.equal(state.active, true);
  assert.equal(calls[calls.length - 1], 'sudo -n /sbin/ifconfig awdl0 up');
  assert.equal(wifi.holding, false);
});

test('leaves a link alone that was already down', async () => {
  const { wifi, calls } = fake({ active: false });
  wifi.start();
  await settle();
  await wifi.stop();
  assert.deepEqual(calls.filter((c) => c.startsWith('sudo')), []);
});

test('does nothing without the permission, or on Windows', async () => {
  const { wifi, calls } = fake({ allowed: false });
  wifi.start();
  await settle();
  assert.equal(wifi.holding, false);
  assert.deepEqual(calls, []);
  const windows = new SteadyWifi(() => {}, async () => ({ code: 0, out: '' }), 'win32', () => true);
  assert.equal(windows.allowed, false);
  assert.equal((await windows.allow()).ok, false);
});

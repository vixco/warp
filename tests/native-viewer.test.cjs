const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');

const { nativeViewerPath, nativeViewerArgs } = require('../dist/electron/native-viewer.js');

test('the native viewer is only looked for on Windows', () => {
  assert.equal(nativeViewerPath('/res', '/app', 'darwin', () => true), null);
  assert.equal(nativeViewerPath('/res', '/app', 'linux', () => true), null);
});

test('an installed app uses the viewer in its resources, a checkout the built one', () => {
  const installed = path.join('/res', 'native', 'warp-viewer.exe');
  const built = path.join('/app', 'native', 'win', 'viewer', 'target', 'release', 'warp-viewer.exe');
  assert.equal(nativeViewerPath('/res', '/app', 'win32', () => true), installed);
  assert.equal(nativeViewerPath(undefined, '/app', 'win32', (file) => file === built), built);
  // Renamed away or never built: none, so the built-in viewer opens.
  assert.equal(nativeViewerPath('/res', '/app', 'win32', () => false), null);
});

test('the command line describes the monitor and never carries the token', () => {
  const args = nativeViewerArgs({
    host: '192.168.1.20', port: 9752, token: 'secret-token', display: 7,
    rect: { x: -1920, y: 0, width: 1920, height: 1080 },
    primary: false, name: 'MacBook Air', input: true, responsive: false, swapCtrlCmd: true,
  });
  assert.deepEqual(args, [
    '--host', '192.168.1.20', '--port', '9752', '--display', '7',
    '--rect', '-1920,0,1920,1080', '--name', 'MacBook Air', '--input', '--swap',
  ]);
  assert.ok(!args.join(' ').includes('secret-token'));
  const primary = nativeViewerArgs({
    host: 'h', port: 1, token: 't', display: 2, rect: { x: 0, y: 0, width: 2560, height: 1440 },
    primary: true, name: 'Mac', input: false, responsive: true, swapCtrlCmd: false,
  });
  assert.ok(primary.includes('--primary') && primary.includes('--focus') && primary.includes('--responsive'));
});

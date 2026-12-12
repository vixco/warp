// Builds the native Windows viewer (native/win/viewer, Rust) and puts
// warp-viewer.exe in native/bin, where the app looks for it and the installer
// picks it up. Without it Warp still works: it shows the picture in its
// built-in viewer.
const { spawnSync } = require('child_process');
const fs = require('fs');
const path = require('path');

const root = path.join(__dirname, '..');
const crate = path.join(root, 'native', 'win', 'viewer');
const out = path.join(root, 'native', 'bin');

if (process.platform !== 'win32') {
  console.log('skip native viewer (Windows only)');
  process.exit(0);
}
fs.mkdirSync(out, { recursive: true });

const built = spawnSync('cargo', ['build', '--release', '--locked'], { cwd: crate, stdio: 'inherit', shell: true });
if (built.error || built.status === 9009 || (built.status !== 0 && spawnSync('cargo', ['--version'], { shell: true }).status !== 0)) {
  console.log('skip native viewer: Rust (cargo) is not installed; the built-in viewer will be used');
  process.exit(0);
}
if (built.status !== 0) {
  console.error('native viewer: build failed');
  process.exit(built.status || 1);
}
fs.copyFileSync(path.join(crate, 'target', 'release', 'warp-viewer.exe'), path.join(out, 'warp-viewer.exe'));
console.log('native viewer built -> native/bin/warp-viewer.exe');

const test = require('node:test');
const assert = require('node:assert/strict');
const net = require('node:net');
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { Worker } = require('node:worker_threads');

const { RELAY_SOURCE } = require('../dist/electron/relay.js');
const HELPER = path.join(__dirname, '..', 'native', 'bin', 'warp-host');
const haveHelper = process.platform === 'darwin' && fs.existsSync(HELPER);

/** Stands in for the engine: sends back whatever it gets. */
function echoServer() {
  return new Promise((resolve) => {
    const server = net.createServer((socket) => { socket.on('error', () => {}); socket.pipe(socket); });
    server.listen(0, '127.0.0.1', () => resolve(server));
  });
}

function startRelay(target, helper) {
  return new Promise((resolve, reject) => {
    const notes = [];
    const worker = new Worker(RELAY_SOURCE, { eval: true, workerData: { port: 0, host: '127.0.0.1', target, helper } });
    worker.on('message', (m) => {
      if (m.note) notes.push(m.note);
      else if (m.ok) resolve({ worker, port: m.port, notes });
      else reject(new Error(m.error));
    });
    worker.once('error', reject);
  });
}

/** Sends `bytes` of random data through the relay and returns whether the same came back. */
function roundTrip(port, bytes) {
  return new Promise((resolve) => {
    const data = crypto.randomBytes(bytes);
    const sentHash = crypto.createHash('sha256').update(data).digest('hex');
    const back = crypto.createHash('sha256');
    let got = 0, done = false;
    const finish = (ok) => { if (!done) { done = true; clearTimeout(limit); socket.destroy(); resolve(ok); } };
    const socket = net.connect({ host: '127.0.0.1', port }, () => socket.write(data));
    socket.on('data', (chunk) => { back.update(chunk); got += chunk.length; if (got >= bytes) finish(back.digest('hex') === sentHash); });
    socket.on('error', () => finish(false));
    socket.on('close', () => finish(false));
    const limit = setTimeout(() => finish(false), 20000);
  });
}

test('the helper carries a connection both ways, byte for byte', { skip: !haveHelper }, async () => {
  const engine = await echoServer();
  const relay = await startRelay(engine.address().port, HELPER);
  assert.equal(await roundTrip(relay.port, 24 * 1024 * 1024), true);
  // Several at once, like the screens, sound and input of one session.
  assert.deepEqual(await Promise.all([1, 2, 3, 4, 5].map(() => roundTrip(relay.port, 2 * 1024 * 1024))), [true, true, true, true, true]);
  assert.deepEqual(relay.notes, ['connections are carried by the helper, at the highest priority']);
  await relay.worker.terminate(); engine.close();
});

test('without a helper the app carries the connection itself', async () => {
  const engine = await echoServer();
  const relay = await startRelay(engine.address().port, '');
  assert.equal(await roundTrip(relay.port, 4 * 1024 * 1024), true);
  await relay.worker.terminate(); engine.close();
});

test('a helper that is missing costs no connection', async () => {
  const engine = await echoServer();
  const relay = await startRelay(engine.address().port, '/nonexistent/warp-host');
  assert.equal(await roundTrip(relay.port, 1024 * 1024), true);
  assert.equal(await roundTrip(relay.port, 1024 * 1024), true);
  await new Promise((resolve) => setTimeout(resolve, 50));
  assert.match(relay.notes.join(' | '), /carried by the app itself/);
  await relay.worker.terminate(); engine.close();
});

test('a helper that carries nothing is given up after two connections', { skip: process.platform === 'win32' }, async () => {
  const engine = await echoServer();
  const relay = await startRelay(engine.address().port, '/usr/bin/false');
  assert.equal(await roundTrip(relay.port, 64 * 1024), false);
  assert.equal(await roundTrip(relay.port, 64 * 1024), false);
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.equal(await roundTrip(relay.port, 1024 * 1024), true);
  await relay.worker.terminate(); engine.close();
});

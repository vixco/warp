// The network side of the host engine.
//
// The engine only listens on this Mac. macOS's firewall asks permission per
// program, and the app already has it; a helper program that listened itself
// would make the user answer that question again (and the picture would stay
// black until they did). So the app accepts each connection, on a thread of
// its own, and then gets out of the way: the accepted connection is handed to
// a small helper (`warp-host relay`) that carries it to the engine at the
// highest priority and marked as live picture and sound. Copying the bytes
// inside the app, as it used to, left every frame and every answer waiting on
// an ordinary thread of a large program.
//
// If the helper cannot be used (missing, or two connections in a row that
// never carried a byte), the app copies the bytes itself again.

/** Runs in a worker thread: workerData = { port, target, helper }. */
export const RELAY_SOURCE = `
const net = require('net');
const { spawn } = require('child_process');
const { workerData, parentPort } = require('worker_threads');
const fs = require('fs');
let useHelper = false, proven = false, failures = 0, announced = false;
// Only a helper that is there and may be run: a start that fails leaves the
// connection in no state to be carried by the app after all.
try { if (workerData.helper) { fs.accessSync(workerData.helper, fs.constants.X_OK); useHelper = true; } } catch (error) { /* the app carries them */ }
if (workerData.helper && !useHelper) parentPort.postMessage({ note: 'connections are carried by the app itself (no helper in this build)' });

const viaApp = (client) => {
  const engine = net.connect({ host: '127.0.0.1', port: workerData.target });
  client.setNoDelay(true); engine.setNoDelay(true);
  client.setKeepAlive(true, 10000);
  const end = () => { client.destroy(); engine.destroy(); };
  client.on('error', end); engine.on('error', end);
  client.on('close', end); engine.on('close', end);
  client.pipe(engine); engine.pipe(client);
};
const giveUp = (why) => {
  if (!useHelper) return;
  useHelper = false;
  parentPort.postMessage({ note: 'connections are carried by the app itself (' + why + ')' });
};

// Paused on arrival: not one byte is read here, so the helper gets them all.
const server = net.createServer({ pauseOnConnect: true }, (client) => {
  client.on('error', () => {});
  if (!useHelper) return viaApp(client);
  let child, started = false;
  try {
    child = spawn(workerData.helper, ['relay', String(workerData.target)], { stdio: ['ignore', 'pipe', 'ignore', client] });
  } catch (error) { giveUp('helper did not start'); client.destroy(); return; }
  child.once('spawn', () => {
    started = true;
    if (!announced) { announced = true; parentPort.postMessage({ note: 'connections are carried by the helper, at the highest priority' }); }
    client.destroy();   // closes only the app's copy; the helper holds the connection now
  });
  // This one connection is lost (the client asks again); the next ones are carried by the app.
  child.once('error', () => { if (!started) { giveUp('helper did not start'); client.destroy(); } });
  // The helper's first line says the connection carries data; later lines are
  // what the system measures on it, for the log.
  const peer = String(client.remotePort || '');
  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (text) => {
    proven = true; failures = 0;
    for (const line of String(text).split('\\n')) if (line.startsWith('tcp ')) parentPort.postMessage({ note: 'connection ' + peer + ': ' + line.slice(4) });
  });
  child.once('exit', (code) => { if (code !== 0 && !proven && ++failures >= 2) giveUp('helper carried nothing'); });
});
server.on('error', (error) => parentPort.postMessage({ error: String(error && error.message || error) }));
server.listen(workerData.port, workerData.host || '0.0.0.0', () => parentPort.postMessage({ ok: true, port: server.address().port }));
`;

const test = require('node:test');
const assert = require('node:assert/strict');
const vm = require('node:vm');

// Runs the real player (the code the audio thread runs) against a simulated
// Mac and network, and listens to what comes out.
async function loadPlayer() {
  const { AUDIO_WORKLET } = await import('../dist/renderer/audio.js');
  const registered = {};
  const sandbox = {
    currentTime: 0,
    sampleRate: 48000,
    AudioWorkletProcessor: class { constructor() { this.port = { postMessage() {}, onmessage: null }; } },
    registerProcessor: (name, cls) => { registered[name] = cls; },
  };
  vm.createContext(sandbox);
  vm.runInContext(AUDIO_WORKLET, sandbox);
  return { sandbox, Player: registered['warp-player'] };
}

/**
 * @param seconds   how long to play
 * @param delayMs   (timeSeconds) => network delay for a packet sent at that time
 * @param drift     how much faster the Mac's sound clock runs than ours
 */
async function simulate({ seconds, delayMs, drift = 0 }) {
  const { sandbox, Player } = await loadPlayer();
  const player = new Player();
  const RATE = 48000, TONE = 440, AMP = 0.5;

  // The Mac hands sound out once per 1024 frames of its clock, in packets of
  // 960: usually one, now and then two at once (this is what it really does).
  const packets = [];
  let produced = 0, sent = 0, phase = 0, seq = 0;
  const step = 2 * Math.PI * TONE / RATE;
  for (let cycle = 1; cycle * 1024 / (RATE * (1 + drift)) < seconds; cycle++) {
    const time = cycle * 1024 / (RATE * (1 + drift));
    produced = cycle * 1024;
    while (produced - sent >= 960) {
      const buffer = new ArrayBuffer(8 + 960 * 4);
      new DataView(buffer).setUint8(0, 2);
      const pcm = new Int16Array(buffer, 8);
      for (let i = 0; i < 960; i++) {
        const v = Math.round(Math.sin(phase) * AMP * 32767);
        pcm[i * 2] = v; pcm[i * 2 + 1] = v;
        phase += step;
      }
      sent += 960;
      packets.push({ at: time + delayMs(time, seq++) / 1000, buffer });
    }
  }
  // One connection: packets never overtake each other.
  for (let i = 1; i < packets.length; i++) packets[i].at = Math.max(packets[i].at, packets[i - 1].at);

  const result = { clicks: 0, silentAfterStart: 0, started: -1, samples: 0, waiting: [], player };
  let next = 0, previous = 0, playedSomething = false;
  // The steepest step a 440 Hz tone of this size can make between two samples.
  const steepest = AMP * step * 1.6;
  const quanta = Math.floor(seconds * RATE / 128);
  for (let q = 0; q < quanta; q++) {
    sandbox.currentTime = q * 128 / RATE;
    while (next < packets.length && packets[next].at <= sandbox.currentTime) player.push(packets[next++].buffer);
    const left = new Float32Array(128), right = new Float32Array(128);
    player.process([], [[left, right]]);
    for (let i = 0; i < 128; i++) {
      const v = left[i];
      assert.equal(right[i], v);
      if (Math.abs(v - previous) > steepest) result.clicks++;
      if (v !== 0 && !playedSomething) { playedSomething = true; result.started = sandbox.currentTime; }
      previous = v;
    }
    if (q % 375 === 0 && playedSomething) result.waiting.push(player.write - player.read);
  }
  assert.ok(result.started >= 0, 'sound was played');
  return result;
}

const mean = (list) => list.reduce((a, b) => a + b, 0) / list.length;

test('plays an ordinary connection without a single gap or click', async () => {
  let seed = 1;
  const random = () => { seed = (seed * 16807) % 2147483647; return seed / 2147483647; };
  const r = await simulate({ seconds: 120, delayMs: () => 2 + random() * 8 });
  assert.equal(r.player.underruns, 0);
  assert.equal(r.player.skips, 0);
  assert.equal(r.clicks, 0);
  assert.ok(r.started < 0.2, `sound starts quickly (${r.started}s)`);
  const waitingMs = mean(r.waiting.slice(5)) / 48;
  assert.ok(waitingMs > 25 && waitingMs < 90, `keeps a small buffer (${waitingMs.toFixed(1)} ms)`);
});

test('follows a sound clock that runs fast or slow without gaps', async () => {
  for (const drift of [0.0003, -0.0003]) {
    const r = await simulate({ seconds: 300, delayMs: () => 3, drift });
    assert.equal(r.player.underruns, 0, `drift ${drift}`);
    assert.equal(r.player.skips, 0, `drift ${drift}`);
    assert.equal(r.clicks, 0, `drift ${drift}`);
    const late = r.waiting.slice(-20).map((w) => w / 48);
    assert.ok(Math.max(...late) < 100 && Math.min(...late) > 15, `buffer stays put (${Math.min(...late).toFixed(0)}-${Math.max(...late).toFixed(0)} ms)`);
  }
});

test('a stall costs one soft gap, and the next ones are absorbed', async () => {
  // Every 10 seconds the network holds everything for 90 ms (a Wi-Fi scan).
  const delay = (t) => { const into = t % 10; return 3 + (t > 5 && into < 0.09 ? (0.09 - into) * 1000 : 0); };
  const r = await simulate({ seconds: 65, delayMs: delay });
  assert.ok(r.player.underruns <= 1, `ran dry ${r.player.underruns} times`);
  assert.equal(r.clicks, 0);
  assert.ok(r.player.target / 48 < 200);
});

test('a pause in the stream is not mistaken for a bad connection', async () => {
  // The Mac stops sending for three seconds (its sound capture restarted).
  const r = await simulate({ seconds: 30, delayMs: (t) => (t > 10 ? 3003 : 3) });
  assert.equal(r.clicks, 0);
  assert.ok(r.player.target / 48 < 90, `target ${(r.player.target / 48).toFixed(0)} ms`);
});

test('after a long stall it returns to the present instead of staying late', async () => {
  const delay = (t) => (t > 10 && t < 10.8 ? (10.8 - t) * 1000 : 3);
  const r = await simulate({ seconds: 30, delayMs: delay });
  assert.equal(r.clicks, 0);
  const end = r.waiting.slice(-5).map((w) => w / 48);
  assert.ok(Math.max(...end) < 90, `not left behind (${Math.max(...end).toFixed(0)} ms waiting)`);
  assert.ok(r.player.underruns <= 1);
});

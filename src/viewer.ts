// One viewer window shows one of the host's displays on one of this
// computer's monitors. Frames arrive as hardware-encoded video over a
// WebSocket straight from the host's native engine, are decoded by this
// computer's GPU and drawn the moment they are ready. The pointer is this
// computer's own cursor (wearing the Mac's cursor image), so it never lags.

import { CODE_TO_MAC } from './keymap.js';
import { startAudio, type AudioStats } from './audio.js';
import type { WarpApi } from './warp';

declare global {
  interface Window { warp: WarpApi }
  interface Navigator { keyboard?: { lock(keys?: string[]): Promise<void>; unlock(): void } }
}

const query = new URLSearchParams(location.search);
const flag = (name: string) => query.get(name) === '1';
const config = {
  host: query.get('host') || '127.0.0.1',
  port: Number(query.get('port')) || 9752,
  token: query.get('token') || '',
  display: Number(query.get('display')) || 0,
  width: Number(query.get('w')) || 1920,
  height: Number(query.get('h')) || 1080,
  primary: flag('primary'),
  name: query.get('name') || 'Mac',
  input: flag('input'),
  audio: flag('audio'),
  mic: flag('mic'),
  windowed: flag('windowed'),
};
let responsive = flag('responsive');
let swapCtrlCmd = flag('swap');

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const canvas = $<HTMLCanvasElement>('screen');
const statusBox = $('status');
const statusText = $('status-text');

canvas.width = config.width;
canvas.height = config.height;
const context = canvas.getContext('2d', { alpha: false, desynchronized: true })!;

// With Windows set to a zoom like 175 %, a full-screen window comes out a
// fraction of a pixel larger or smaller than the screen, and the whole picture
// would be resampled to fit: everything a little soft. When the window is the
// picture's size to within a couple of pixels, show the picture pixel for pixel.
let pixelExact = false;
function fitPicture(): void {
  const dpr = window.devicePixelRatio || 1;
  pixelExact = Math.abs(window.innerWidth * dpr - canvas.width) <= 2 &&
    Math.abs(window.innerHeight * dpr - canvas.height) <= 2;
  canvas.style.width = pixelExact ? `${canvas.width / dpr}px` : '';
  canvas.style.height = pixelExact ? `${canvas.height / dpr}px` : '';
  canvas.style.imageRendering = pixelExact ? 'pixelated' : '';
}
fitPicture();
window.addEventListener('resize', fitPicture);

// ---------------------------------------------------------------------------
// Connection + decoding

const HEVC = 'hvc1.1.6.L153.B0';
const H264 = 'avc1.640033';

let socket: WebSocket | null = null;
let decoder: VideoDecoder | null = null;
let codec: 'hevc' | 'h264' = 'hevc';
let waitingForKey = true;
let lastKeyRequest = 0;
let firstFrameShown = false;
let closed = false;
let reconnects = 0;
let cursorInVideo = false;
let stopAudio: (() => void) | null = null;
let audioStats: AudioStats | null = null;
let clockOffset: number | null = null; // host clock minus ours, in ms
const inFlight = new Map<number, number>(); // frame timestamp -> sequence number

const stats = { frames: 0, bytes: 0, delaySum: 0, delayCount: 0, fps: 0, mbps: 0, delay: 0, hostFps: 0, rtt: 0 };

function setStatus(text: string | null) {
  if (text === null) { statusBox.hidden = true; return; }
  statusText.textContent = text;
  statusBox.hidden = false;
}

function send(message: object) {
  if (socket && socket.readyState === WebSocket.OPEN) socket.send(JSON.stringify(message));
}

function requestKey() {
  const now = performance.now();
  if (now - lastKeyRequest < 250) return;
  lastKeyRequest = now;
  send({ t: 'key' });
}

async function pickCodec(): Promise<'hevc' | 'h264'> {
  try {
    const support = await VideoDecoder.isConfigSupported({
      codec: HEVC, hardwareAcceleration: 'prefer-hardware', optimizeForLatency: true,
    });
    if (support.supported) return 'hevc';
  } catch { /* fall through */ }
  return 'h264';
}

function createDecoder() {
  try { decoder?.close(); } catch { /* already closed */ }
  inFlight.clear();
  waitingForKey = true;
  decoder = new VideoDecoder({
    output: present,
    error: (error) => {
      console.error('decoder:', error.message);
      createDecoder();
      requestKey();
    },
  });
  // No `description`: the stream is Annex-B with parameter sets in band.
  decoder.configure({
    codec: codec === 'hevc' ? HEVC : H264,
    hardwareAcceleration: 'prefer-hardware',
    optimizeForLatency: true,
  });
}

function present(frame: VideoFrame) {
  const sequence = inFlight.get(frame.timestamp);
  inFlight.delete(frame.timestamp);
  // After a hold-up on the network a handful of frames arrive at once. Only
  // the newest is worth drawing; the others are passed over (and still
  // reported, so the Mac knows this computer is catching up).
  if ((decoder?.decodeQueueSize ?? 0) > 2) {
    frame.close();
    if (sequence !== undefined) send({ t: 'a', s: sequence, q: decoder?.decodeQueueSize ?? 0 });
    return;
  }
  if (canvas.width !== frame.displayWidth || canvas.height !== frame.displayHeight) {
    canvas.width = frame.displayWidth;
    canvas.height = frame.displayHeight;
    fitPicture();
  }
  context.drawImage(frame, 0, 0);
  if (clockOffset !== null) {
    const delay = performance.now() + clockOffset - frame.timestamp / 1000;
    if (delay > -5 && delay < 2000) { stats.delaySum += delay; stats.delayCount += 1; }
  }
  frame.close();
  stats.frames += 1;
  if (sequence !== undefined) send({ t: 'a', s: sequence, q: decoder?.decodeQueueSize ?? 0 });
  if (!firstFrameShown) {
    firstFrameShown = true;
    reconnects = 0;
    setStatus(null);
  }
}

function onVideo(buffer: ArrayBuffer) {
  if (!decoder || decoder.state !== 'configured') return;
  const view = new DataView(buffer);
  const isKey = (view.getUint8(1) & 1) !== 0;
  const sequence = view.getUint32(4, true);
  const captured = Number(view.getBigUint64(8, true));
  stats.bytes += buffer.byteLength;

  if (waitingForKey) {
    if (!isKey) { requestKey(); return; }
    waitingForKey = false;
  } else if (decoder.decodeQueueSize > 30) {
    // The decoder is hopelessly behind (a short backlog is simply decoded,
    // see present): skip ahead to a fresh picture.
    waitingForKey = true;
    inFlight.clear();
    requestKey();
    return;
  }
  // A sharpening pass carries the time of the picture it repeats; two of them
  // in the decoder at once must not be taken for one frame, or one of the two
  // would never be reported back.
  let timestamp = captured;
  while (inFlight.has(timestamp)) timestamp += 1;
  inFlight.set(timestamp, sequence);
  if (inFlight.size > 64) inFlight.delete(inFlight.keys().next().value!);
  try {
    decoder.decode(new EncodedVideoChunk({
      type: isKey ? 'key' : 'delta', timestamp, data: new Uint8Array(buffer, 24),
    }));
  } catch {
    createDecoder();
    requestKey();
  }
}

function onMessage(m: any) {
  switch (m.t) {
    case 'ready':
      cursorInVideo = m.cursor === 'video';
      applyCursor();
      break;
    case 'cur':
      setCursor(m);
      break;
    case 'cursor-mode':
      cursorInVideo = m.mode === 'video';
      applyCursor();
      break;
    case 'pong': {
      const now = performance.now();
      const rtt = now - Number(m.c);
      if (rtt >= 0 && rtt < 1000) {
        stats.rtt = rtt;
        const offset = Number(m.h) - (Number(m.c) + rtt / 2);
        clockOffset = clockOffset === null ? offset : clockOffset * 0.8 + offset * 0.2;
      }
      break;
    }
    case 'st':
      stats.hostFps = Number(m.cap) || 0;
      break;
    case 'error':
      fail(m.error === 'unauthorized' ? 'The session has ended' : String(m.error || 'The host stopped the stream'));
      break;
    case 'gone':
      fail('That display is no longer available');
      break;
  }
}

function connect() {
  if (closed) return;
  createDecoder();
  const ws = new WebSocket(`ws://${config.host}:${config.port}`);
  ws.binaryType = 'arraybuffer';
  socket = ws;
  ws.onopen = () => {
    send({ t: 'start', token: config.token, display: config.display, codec, responsive });
    send({ t: 'ping', c: performance.now() });
  };
  ws.onmessage = (event) => {
    if (typeof event.data === 'string') {
      try { onMessage(JSON.parse(event.data)); } catch { /* ignore */ }
    } else if (new Uint8Array(event.data, 0, 1)[0] === 1) {
      onVideo(event.data);
    }
  };
  ws.onclose = () => {
    if (socket !== ws || closed) return;
    socket = null;
    if (reconnects >= 4) { fail('Lost the connection to ' + config.name); return; }
    reconnects += 1;
    firstFrameShown = false;
    setStatus('Reconnecting…');
    setTimeout(connect, 400 * reconnects);
  };
}

/** Starts the stream again with the current settings. */
function restart() {
  const old = socket;
  socket = null;
  try { old?.close(); } catch { /* closing */ }
  firstFrameShown = false;
  connect();
}

function fail(message: string) {
  if (closed) return;
  closed = true;
  stopAudio?.();
  setStatus(message);
  setTimeout(() => window.warp.viewerDisconnect(), 1800);
}

function disconnect() {
  closed = true;
  stopAudio?.();
  send({ t: 'reset' });
  window.warp.viewerDisconnect();
}

// A few bytes twenty times a second, so the Mac never sees this connection as
// idle: after an idle moment its next frame would go out in slow steps.
setInterval(() => send({ t: 'k' }), 50);

setInterval(() => {
  send({ t: 'ping', c: performance.now() });
  // Still waiting for a full picture a second later: ask again. Without this
  // a request that got lost would leave the screen standing still for good.
  if (waitingForKey && firstFrameShown) { lastKeyRequest = 0; requestKey(); }
}, 1000);
setInterval(() => {
  stats.fps = stats.frames;
  stats.mbps = stats.bytes * 8 / 1_000_000;
  stats.delay = stats.delayCount ? stats.delaySum / stats.delayCount : 0;
  // What this side measures, for the Mac's log of the session.
  if (stats.frames > 0) send({ t: 'vs', d: Math.round(stats.delay * 10) / 10, r: Math.round(stats.rtt * 10) / 10 });
  stats.frames = 0; stats.bytes = 0; stats.delaySum = 0; stats.delayCount = 0;
  updateBarStats();
  if (config.windowed) {
    console.log(`stats display=${config.display} ${canvas.width}x${canvas.height}${pixelExact ? ' exact' : ' scaled'} ${codec} fps=${stats.fps} ` +
      `delay=${stats.delay.toFixed(1)}ms mbps=${stats.mbps.toFixed(1)} rtt=${stats.rtt.toFixed(1)}ms queue=${decoder?.decodeQueueSize}` +
      (audioStats ? ` audio=${(audioStats.waiting / 48).toFixed(0)}/${(audioStats.target / 48).toFixed(0)}ms dry=${audioStats.underruns} skip=${audioStats.skips}` : ''));
  }
}, 1000);

// ---------------------------------------------------------------------------
// Cursor: the host sends the Mac's cursor image whenever it changes and this
// computer's own (hardware) cursor wears it.

const cursorCache = new Map<string, string>();
let cursorCss = 'default';
let cursorLoad = 0;
// The Mac hides its pointer while typing and during films, and expects hand
// movement to bring it back. It does not always notice ours, so the pointer
// here is only ever hidden until this computer's own mouse moves.
let hostHidden = false;
let pointerHidden = false;
const pointerAt = { x: 0, y: 0 };
const hiddenAt = { x: 0, y: 0 };

function applyCursor() {
  if (cursorInVideo) canvas.style.cursor = 'none';
  else if (!config.input) canvas.style.cursor = 'default';
  else canvas.style.cursor = pointerHidden ? 'none' : cursorCss;
}

function revealPointer() {
  if (!pointerHidden) return;
  pointerHidden = false;
  applyCursor();
}

function setCursor(m: any) {
  const hidden = !!m.hidden;
  if (hidden && !hostHidden) {
    pointerHidden = true;
    hiddenAt.x = pointerAt.x;
    hiddenAt.y = pointerAt.y;
  } else if (!hidden) {
    pointerHidden = false;
  }
  hostHidden = hidden;
  applyCursor();
  if (typeof m.png !== 'string') return;

  // A shape that finishes loading late must not replace a newer one.
  const load = ++cursorLoad;
  const cached = cursorCache.get(m.png);
  if (cached) { cursorCss = cached; applyCursor(); return; }

  const image = new Image();
  image.onload = () => {
    // The Mac display is not scaled, so one Mac point is one pixel here.
    const dpr = window.devicePixelRatio || 1;
    const scaleX = canvas.clientWidth * dpr / canvas.width || 1;
    const width = Math.max(1, Math.min(128, Math.round(Number(m.sw) * scaleX)));
    const height = Math.max(1, Math.min(128, Math.round(Number(m.sh) * scaleX)));
    const surface = document.createElement('canvas');
    surface.width = width;
    surface.height = height;
    surface.getContext('2d')!.drawImage(image, 0, 0, width, height);
    const url = surface.toDataURL('image/png');
    const hx = Math.round(Number(m.hx) * scaleX / dpr);
    const hy = Math.round(Number(m.hy) * scaleX / dpr);
    const css = dpr === 1
      ? `url(${url}) ${hx} ${hy}, default`
      : `-webkit-image-set(url(${url}) ${dpr}x) ${hx} ${hy}, default`;
    if (cursorCache.size > 64) cursorCache.clear();
    cursorCache.set(m.png, css);
    if (load !== cursorLoad) return;
    cursorCss = css;
    applyCursor();
  };
  image.src = 'data:image/png;base64,' + m.png;
}

// ---------------------------------------------------------------------------
// Input

let barOpen = false;
let buttonsDown = 0;
let pendingMove: { x: number; y: number } | null = null;
let moveTimer: number | null = null;
let lastMoveSent = 0;
const MOVE_INTERVAL_MS = 4; // up to 250 pointer updates per second

function position(event: MouseEvent) {
  const rect = canvas.getBoundingClientRect();
  // While a button is held the pointer may leave this monitor (dragging a
  // window to the next one); the host's displays are arranged like ours, so
  // the position simply continues past the edge.
  const limit = buttonsDown ? 4 : 0;
  const clamp = (v: number) => Math.min(1 + limit - 0.0001, Math.max(-limit, v));
  return {
    x: clamp((event.clientX - rect.left) / rect.width),
    y: clamp((event.clientY - rect.top) / rect.height),
  };
}

function flushMove() {
  moveTimer = null;
  if (!pendingMove) return;
  send({ t: 'mm', d: config.display, x: pendingMove.x, y: pendingMove.y });
  pendingMove = null;
  lastMoveSent = performance.now();
}

function onPointerMove(event: PointerEvent) {
  pointerAt.x = event.clientX;
  pointerAt.y = event.clientY;
  if (pointerHidden && Math.abs(pointerAt.x - hiddenAt.x) + Math.abs(pointerAt.y - hiddenAt.y) > 3) revealPointer();
  pendingMove = position(event);
  const wait = MOVE_INTERVAL_MS - (performance.now() - lastMoveSent);
  if (wait <= 0) flushMove();
  else if (moveTimer === null) moveTimer = window.setTimeout(flushMove, wait);
}

// Raw updates arrive at the mouse's own rate instead of once per drawn frame.
const moveEvent = 'onpointerrawupdate' in window ? 'pointerrawupdate' : 'pointermove';
canvas.addEventListener(moveEvent as 'pointermove', onPointerMove);
canvas.addEventListener('pointermove', trackTopEdge);

canvas.addEventListener('pointerdown', (event) => {
  event.preventDefault();
  revealPointer();
  try { canvas.setPointerCapture(event.pointerId); } catch { /* unsupported */ }
  if (moveTimer !== null) { clearTimeout(moveTimer); moveTimer = null; }
  pendingMove = null;
  buttonsDown |= 1 << event.button;
  send({ t: 'md', b: event.button, d: config.display, ...position(event) });
});

canvas.addEventListener('pointerup', (event) => {
  event.preventDefault();
  const where = position(event);
  buttonsDown &= ~(1 << event.button);
  if (!buttonsDown) { try { canvas.releasePointerCapture(event.pointerId); } catch { /* not captured */ } }
  send({ t: 'mu', b: event.button, d: config.display, ...where });
});

canvas.addEventListener('wheel', (event) => {
  event.preventDefault();
  const unit = event.deltaMode === 1 ? 40 : event.deltaMode === 2 ? 800 : 1;
  send({ t: 'sc', dx: Math.round(event.deltaX * unit), dy: Math.round(event.deltaY * unit) });
}, { passive: false });

window.addEventListener('contextmenu', (event) => event.preventDefault());
// Mouse back/forward buttons must not navigate this page.
window.addEventListener('mouseup', (event) => { if (event.button > 2) event.preventDefault(); });

// A Windows keyboard driving a Mac: Ctrl acts as Command (so Ctrl+C, Ctrl+V,
// Ctrl+T do what the hands expect) and the Windows key acts as Control.
function remap(code: string): string {
  if (!swapCtrlCmd) return code;
  switch (code) {
    case 'ControlLeft': return 'MetaLeft';
    case 'ControlRight': return 'MetaRight';
    case 'MetaLeft': return 'ControlLeft';
    case 'MetaRight': return 'ControlRight';
    default: return code;
  }
}

function sendKey(down: boolean, code: string, repeat = false) {
  const k = CODE_TO_MAC[code];
  if (k !== undefined) send(down ? { t: 'kd', k, r: repeat } : { t: 'ku', k });
}

// Alt+Tab becomes Command+Tab: the same gesture, the Mac's app switcher.
let altTab = false;

window.addEventListener('keydown', (event) => {
  // Always available, also while every key is captured: leave the session.
  if (event.ctrlKey && event.shiftKey && event.code === 'KeyQ') {
    event.preventDefault();
    disconnect();
    return;
  }
  if (barOpen && event.code === 'Escape') { event.preventDefault(); closeBar(); return; }
  event.preventDefault();
  if (event.code === 'Tab' && event.altKey && !event.ctrlKey && !event.metaKey) {
    if (!altTab) {
      altTab = true;
      sendKey(false, 'AltLeft');
      sendKey(false, 'AltRight');
      sendKey(true, 'MetaLeft');
    }
    sendKey(true, 'Tab', event.repeat);
    return;
  }
  sendKey(true, remap(event.code), event.repeat);
});

window.addEventListener('keyup', (event) => {
  event.preventDefault();
  if (altTab && event.code === 'Tab') { sendKey(false, 'Tab'); return; }
  if (altTab && (event.code === 'AltLeft' || event.code === 'AltRight')) {
    altTab = false;
    sendKey(false, 'MetaLeft');
    return;
  }
  sendKey(false, remap(event.code));
});

// Nothing may stay pressed on the Mac when this window loses the keyboard.
window.addEventListener('blur', () => {
  altTab = false;
  buttonsDown = 0;
  send({ t: 'reset' });
});

// The Windows key, Alt+Tab and friends only reach the page while it is in
// script-requested fullscreen with the keyboard locked.
let locking = false;
async function captureKeyboard() {
  if (config.windowed || locking || closed) return;
  locking = true;
  try {
    if (!document.fullscreenElement) await document.documentElement.requestFullscreen();
    await navigator.keyboard?.lock();
  } catch { /* needs a first click or key press; retried then */ }
  finally { locking = false; }
}
window.addEventListener('pointerdown', captureKeyboard);
window.addEventListener('keydown', captureKeyboard, { once: true });
window.addEventListener('focus', captureKeyboard);

// ---------------------------------------------------------------------------
// The session bar: on the primary monitor only, rest the pointer against the
// very top edge for two seconds.

const bar = $('bar');
const dwell = $('dwell');
const DWELL_MS = 2000;
let dwellTimer: number | null = null;
let barHideTimer: number | null = null;

function cancelDwell() {
  if (dwellTimer !== null) { clearTimeout(dwellTimer); dwellTimer = null; }
  dwell.classList.remove('run');
}

function trackTopEdge(event: PointerEvent) {
  if (!config.primary || barOpen) return;
  const atTop = event.clientY <= 1 && buttonsDown === 0;
  if (!atTop) { cancelDwell(); return; }
  if (dwellTimer !== null) return;
  dwell.classList.add('run');
  dwellTimer = window.setTimeout(() => { cancelDwell(); openBar(); }, DWELL_MS);
}

function openBar() {
  barOpen = true;
  bar.classList.add('open');
  updateBarStats();
  scheduleBarHide(4000);
}

function closeBar() {
  barOpen = false;
  bar.classList.remove('open');
  if (barHideTimer !== null) { clearTimeout(barHideTimer); barHideTimer = null; }
}

function scheduleBarHide(ms: number) {
  if (barHideTimer !== null) clearTimeout(barHideTimer);
  barHideTimer = window.setTimeout(closeBar, ms);
}

bar.addEventListener('pointerenter', () => {
  if (barHideTimer !== null) { clearTimeout(barHideTimer); barHideTimer = null; }
});
bar.addEventListener('pointerleave', () => scheduleBarHide(900));
canvas.addEventListener('pointerleave', cancelDwell);

function updateBarStats() {
  if (!barOpen) return;
  $('bar-name').textContent = config.name;
  const delay = stats.delay ? `${Math.round(stats.delay)} ms` : '– ms';
  $('bar-stats').textContent = `${stats.fps} fps    ${delay}    ${stats.mbps.toFixed(1)} Mbit/s`;
  $<HTMLButtonElement>('bar-mode').setAttribute('aria-pressed', String(responsive));
  $<HTMLButtonElement>('bar-keys').setAttribute('aria-pressed', String(swapCtrlCmd));
}

$('bar-disconnect').addEventListener('click', disconnect);
$('bar-mode').addEventListener('click', () => {
  responsive = !responsive;
  window.warp.viewerSetting({ responsive });
  updateBarStats();
  restart();
});
$('bar-keys').addEventListener('click', () => {
  swapCtrlCmd = !swapCtrlCmd;
  window.warp.viewerSetting({ swapCtrlCmd });
  send({ t: 'reset' });
  updateBarStats();
});

window.warp.onViewerSetting((patch: { responsive?: boolean; swapCtrlCmd?: boolean }) => {
  if (typeof patch.swapCtrlCmd === 'boolean') swapCtrlCmd = patch.swapCtrlCmd;
  if (typeof patch.responsive === 'boolean' && patch.responsive !== responsive) {
    responsive = patch.responsive;
    restart();
  }
});

// ---------------------------------------------------------------------------

async function main() {
  setStatus(`Connecting to ${config.name}…`);
  if (typeof VideoDecoder === 'undefined') { fail('This computer cannot decode the stream'); return; }
  codec = await pickCodec();
  connect();
  if (config.primary && (config.audio || config.mic)) {
    startAudio({
      host: config.host, port: config.port, token: config.token, play: config.audio, mic: config.mic,
      onStats: (s) => { audioStats = s; },
    }).then((stop) => { if (closed) stop(); else stopAudio = stop; })
      .catch((error) => console.warn('audio:', error));
  }
}

void main();

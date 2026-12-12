// The session bar that goes with the native Windows viewer. The picture is
// drawn by warp-viewer.exe, which has no buttons of its own; this small window
// sits hidden above it and is shown when the pointer has rested against the
// top edge. It also plays the Mac's sound and sends the microphone, exactly as
// the built-in viewer does.

import { startAudio } from './audio.js';
import type { WarpApi } from './warp';

declare global {
  interface Window { warp: WarpApi }
}

const query = new URLSearchParams(location.search);
const flag = (name: string) => query.get(name) === '1';
const config = {
  host: query.get('host') || '127.0.0.1',
  port: Number(query.get('port')) || 9752,
  token: query.get('token') || '',
  name: query.get('name') || 'Mac',
  audio: flag('audio'),
  mic: flag('mic'),
};
let responsive = flag('responsive');
let swapCtrlCmd = flag('swap');

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const bar = $('bar');
let hideTimer: number | null = null;
let stats = { fps: 0, delay: 0, mbps: 0 };

function render() {
  $('bar-name').textContent = config.name;
  const delay = stats.delay ? `${Math.round(stats.delay)} ms` : '– ms';
  $('bar-stats').textContent = `${stats.fps} fps    ${delay}    ${stats.mbps.toFixed(1)} Mbit/s`;
  $<HTMLButtonElement>('bar-mode').setAttribute('aria-pressed', String(responsive));
  $<HTMLButtonElement>('bar-keys').setAttribute('aria-pressed', String(swapCtrlCmd));
}

function close() {
  if (hideTimer !== null) { clearTimeout(hideTimer); hideTimer = null; }
  if (!bar.classList.contains('open')) return;
  bar.classList.remove('open');
  // Let it slide away before the window goes.
  setTimeout(() => { if (!bar.classList.contains('open')) window.warp.barHide(); }, 240);
}

function scheduleHide(ms: number) {
  if (hideTimer !== null) clearTimeout(hideTimer);
  hideTimer = window.setTimeout(close, ms);
}

window.warp.onBarOpen((open: boolean) => {
  if (!open) { close(); return; }
  render();
  bar.classList.add('open');
  scheduleHide(4000);
});

bar.addEventListener('pointerenter', () => {
  if (hideTimer !== null) { clearTimeout(hideTimer); hideTimer = null; }
});
bar.addEventListener('pointerleave', () => scheduleHide(900));

window.warp.onViewerStats((s: { fps?: number; delay?: number; mbps?: number }) => {
  stats = { fps: Number(s.fps) || 0, delay: Number(s.delay) || 0, mbps: Number(s.mbps) || 0 };
  if (bar.classList.contains('open')) render();
});

$('bar-disconnect').addEventListener('click', () => window.warp.viewerDisconnect());
$('bar-mode').addEventListener('click', () => {
  responsive = !responsive;
  window.warp.viewerSetting({ responsive });
  render();
});
$('bar-keys').addEventListener('click', () => {
  swapCtrlCmd = !swapCtrlCmd;
  window.warp.viewerSetting({ swapCtrlCmd });
  render();
});
window.warp.onViewerSetting((patch: { responsive?: boolean; swapCtrlCmd?: boolean }) => {
  if (typeof patch.swapCtrlCmd === 'boolean') swapCtrlCmd = patch.swapCtrlCmd;
  if (typeof patch.responsive === 'boolean') responsive = patch.responsive;
  render();
});
window.addEventListener('contextmenu', (event) => event.preventDefault());

render();
if (config.audio || config.mic) {
  startAudio({ host: config.host, port: config.port, token: config.token, play: config.audio, mic: config.mic })
    .catch((error) => console.warn('audio:', error));
}

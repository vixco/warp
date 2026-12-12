// The main window: on a Mac, the host panel (pairing code, permissions); on
// any computer, the list of Macs found on the network with one Connect button.

import type {
  AppState, ClientState, ConnectResult, HostEntry, HostState, MonitorSpec, PublicSettings,
  UpdateState, WarpApi,
} from './warp';

declare global { interface Window { warp: WarpApi } }

const warp = window.warp;
const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const escapeHtml = (value: string) => value.replace(/[&<>"']/g, (c) =>
  ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]!));

let state: AppState;
let connectingTo: string | null = null;
let pairing: { key: string; bad: boolean } | null = null;

const hostKey = (host: { hostId?: string; ip: string; port: number }) => host.hostId || `${host.ip}:${host.port}`;

// ---------------------------------------------------------------------------
// Monitor stage: this computer's monitors, to scale.

function renderStage() {
  const stage = $('stage');
  const monitors = state.monitors;
  if (!monitors.length) { stage.innerHTML = ''; return; }
  const left = Math.min(...monitors.map((m) => m.x));
  const top = Math.min(...monitors.map((m) => m.y));
  const right = Math.max(...monitors.map((m) => m.x + m.w));
  const bottom = Math.max(...monitors.map((m) => m.y + m.h));
  const gap = 6;
  const scale = Math.min(
    (stage.clientWidth - gap * (monitors.length - 1)) / (right - left),
    stage.clientHeight / (bottom - top), 0.085);
  const ordered = [...monitors].sort((a, b) => a.x - b.x);
  stage.innerHTML = ordered.map((m, index) => {
    const style = `left:${Math.round((m.x - left) * scale + index * gap)}px;top:${Math.round((m.y - top) * scale)}px;` +
      `width:${Math.round(m.w * scale)}px;height:${Math.round(m.h * scale)}px`;
    return `<div class="monitor${m.primary ? ' primary' : ''}" style="${style}">` +
      `<b>${m.w} × ${m.h}</b><small>${m.hz} Hz</small></div>`;
  }).join('');
  stage.classList.toggle('connecting', connectingTo !== null);
  stage.classList.toggle('live', state.client.connected);

  const count = monitors.length;
  const note = $('stage-note');
  if (state.client.connected) {
    note.innerHTML = `Connected to ${escapeHtml(state.client.hostName || 'the Mac')}. ` +
      `<button type="button" class="link" id="disconnect">Disconnect</button>`;
    $('disconnect').addEventListener('click', () => void warp.disconnect());
  } else if (connectingTo) {
    note.textContent = 'Connecting…';
  } else {
    note.textContent = count === 1
      ? 'Warp fills this screen at its own resolution and refresh rate.'
      : `Warp fills all ${count} screens, each at its own resolution and refresh rate.`;
  }
}

// ---------------------------------------------------------------------------
// Computers

function describe(host: HostEntry): string {
  if (host.outdated) return 'Needs the same Warp version as this computer';
  if (!host.online) return host.canWake ? 'Asleep or off' : 'Not on the network';
  return host.ip;
}

function renderHosts() {
  const list = $('hosts');
  const hosts = [...state.hosts].sort((a, b) =>
    Number(b.online) - Number(a.online) || a.name.localeCompare(b.name));
  if (!hosts.length) {
    list.innerHTML = `<div class="empty"><strong>Looking for a Mac on this network</strong>` +
      `Open Warp on the Mac you want to use. It appears here by itself as long as both ` +
      `computers are on the same network.</div>`;
    return;
  }
  list.innerHTML = hosts.map((host) => {
    const key = hostKey(host);
    const busy = connectingTo === key;
    const isPairing = pairing?.key === key;
    let action = '';
    if (host.online && !host.outdated) {
      action = `<button type="button" class="button" data-connect="${escapeHtml(key)}"${connectingTo ? ' disabled' : ''}>` +
        `${busy ? 'Connecting…' : 'Connect'}</button>`;
    } else if (host.canWake) {
      action = `<button type="button" class="button quiet" data-wake="${escapeHtml(host.hostId)}">Wake</button>`;
    }
    const forget = host.paired || !host.online
      ? `<button type="button" class="link" data-forget="${escapeHtml(host.hostId)}">Forget</button>` : '';
    const digits = Array.from({ length: 6 }, (_, i) =>
      `<input type="text" inputmode="numeric" maxlength="1" aria-label="Digit ${i + 1}" autocomplete="off">`).join('');
    return `<div class="host-row${isPairing ? ' pairing' : ''}" data-key="${escapeHtml(key)}">` +
      `<div class="host-main"><span class="dot${host.online ? ' on' : ''}"></span>` +
      `<div class="host-text"><div class="host-name">${escapeHtml(host.name)}</div>` +
      `<div class="host-sub">${escapeHtml(describe(host))}</div></div>` +
      `<div class="host-actions">${forget}${action}</div></div>` +
      `<div class="pair"><div><div class="pair-inner"><div class="digits">${digits}</div>` +
      `<p class="${isPairing && pairing!.bad ? 'bad' : ''}">${isPairing && pairing!.bad
        ? 'That code is not right. Check the Mac and try again.'
        : 'Enter the code shown in Warp on the Mac. You only do this once.'}</p></div></div></div></div>`;
  }).join('');

  if (pairing) {
    const first = list.querySelector<HTMLInputElement>('.host-row.pairing .digits input');
    first?.focus();
  }
}

function findHost(key: string): { hostId?: string; ip: string; port: number } | undefined {
  const known = state.hosts.find((host) => hostKey(host) === key);
  if (known) return known;
  const [ip, port] = key.split(':');
  return ip ? { ip, port: Number(port) || 9750 } : undefined;
}

const failures: Record<string, string> = {
  unreachable: 'That computer did not answer. Check that Warp is open on it.',
  locked: 'Too many wrong codes. Wait a minute and try again.',
  version: 'The Mac runs a different Warp version. Update both computers.',
  layout: 'The Mac could not set up the screens.',
  'no-monitors': 'No usable monitor was found on this computer.',
};

async function connect(key: string, code?: string) {
  const host = findHost(key);
  if (!host || connectingTo) return;
  connectingTo = key;
  renderStage();
  renderHosts();
  let result: ConnectResult;
  try {
    result = await warp.connect({ hostId: host.hostId, ip: host.ip, port: host.port, code });
  } catch {
    result = { ok: false, error: 'unreachable' };
  }
  connectingTo = null;
  if (result.ok) {
    pairing = null;
  } else if (result.error === 'need-code' || result.error === 'bad-code') {
    pairing = { key, bad: result.error === 'bad-code' };
  } else {
    pairing = null;
    toast(failures[result.error || ''] || result.message || 'Could not connect.');
  }
  renderStage();
  renderHosts();
  if (pairing?.bad) {
    const digits = document.querySelector('.host-row.pairing .digits');
    digits?.classList.add('shake');
  }
}

function wireHosts() {
  const list = $('hosts');
  list.addEventListener('click', (event) => {
    const target = event.target as HTMLElement;
    const connectKey = target.closest<HTMLElement>('[data-connect]')?.dataset.connect;
    if (connectKey) { void connect(connectKey); return; }
    const wake = target.closest<HTMLElement>('[data-wake]')?.dataset.wake;
    if (wake) {
      void warp.wakeHost(wake).then((r) => toast(r.ok
        ? 'Wake signal sent. The Mac appears here when it is up.'
        : 'Could not send the wake signal.'));
      return;
    }
    const forget = target.closest<HTMLElement>('[data-forget]')?.dataset.forget;
    if (forget) void warp.forgetHost(forget);
  });

  // Code entry: type or paste six digits; the sixth one connects.
  const codeOf = (row: Element) =>
    [...row.querySelectorAll<HTMLInputElement>('.digits input')].map((i) => i.value).join('');
  list.addEventListener('input', (event) => {
    const input = event.target as HTMLInputElement;
    const row = input.closest('.host-row');
    if (!row || !input.closest('.digits')) return;
    input.value = input.value.replace(/\D/g, '').slice(-1);
    if (input.value) (input.nextElementSibling as HTMLInputElement | null)?.focus();
    const code = codeOf(row);
    if (code.length === 6) void connect((row as HTMLElement).dataset.key!, code);
  });
  list.addEventListener('keydown', (event) => {
    const input = event.target as HTMLInputElement;
    if (!input.closest?.('.digits')) return;
    if (event.key === 'Backspace' && !input.value) {
      const previous = input.previousElementSibling as HTMLInputElement | null;
      if (previous) { previous.value = ''; previous.focus(); }
    } else if (event.key === 'Escape') {
      pairing = null;
      renderHosts();
    }
  });
  list.addEventListener('paste', (event) => {
    const input = event.target as HTMLElement;
    const row = input.closest('.host-row') as HTMLElement | null;
    if (!row || !input.closest('.digits')) return;
    event.preventDefault();
    const digits = (event.clipboardData?.getData('text') || '').replace(/\D/g, '').slice(0, 6);
    row.querySelectorAll<HTMLInputElement>('.digits input').forEach((box, i) => { box.value = digits[i] || ''; });
    if (digits.length === 6) void connect(row.dataset.key!, digits);
  });

  const toggle = $('manual-toggle');
  const form = $<HTMLFormElement>('manual');
  toggle.addEventListener('click', () => {
    form.hidden = !form.hidden;
    toggle.setAttribute('aria-expanded', String(!form.hidden));
    if (!form.hidden) $('manual-ip').focus();
  });
  form.addEventListener('submit', (event) => {
    event.preventDefault();
    const ip = $<HTMLInputElement>('manual-ip').value.trim();
    const port = Number($<HTMLInputElement>('manual-port').value) || 9750;
    if (ip) void connect(`${ip}:${port}`);
  });
}

// ---------------------------------------------------------------------------
// Host panel (Mac)

function renderHost() {
  const host: HostState = state.host;
  const panel = $('host');
  panel.hidden = !host.available;
  if (!host.available) return;

  let status = 'Not accepting connections';
  let detail = 'Turn this on to use this Mac from another computer.';
  if (host.error) {
    status = 'Warp could not start hosting';
    detail = host.error;
  } else if (host.client) {
    status = `${host.client.name} is connected`;
    detail = host.client.monitors === 1 ? 'Using one screen.' : `Using ${host.client.monitors} screens.`;
  } else if (host.hosting) {
    status = 'Ready for connections';
    detail = 'Open Warp on your other computer and choose this Mac. A new computer asks for the code once.';
  }

  const needs: string[] = [];
  if (host.hosting && !host.permissions.screen) {
    needs.push(`<li><span class="mark"></span><div><strong>Screen Recording is off</strong>` +
      `<span>macOS needs it to show this Mac's screen. Restart Warp after allowing it.</span></div>` +
      `<button type="button" class="button quiet" data-permission="screen">Allow</button>` +
      `<button type="button" class="link" data-relaunch>Restart Warp</button></li>`);
  }
  if (host.hosting && !host.permissions.accessibility) {
    needs.push(`<li><span class="mark"></span><div><strong>Accessibility is off</strong>` +
      `<span>macOS needs it for the other computer's mouse and keyboard.</span></div>` +
      `<button type="button" class="button quiet" data-permission="accessibility">Allow</button></li>`);
  }

  const code = host.code.slice(0, 3) + '<span>' + host.code.slice(3) + '</span>';
  const devices = host.devices.length
    ? `<p class="devices">Paired: ${host.devices.map((d) =>
        `${escapeHtml(d.name)} <button type="button" class="link" data-forget-device="${escapeHtml(d.id)}">remove</button>`).join(', ')}</p>`
    : '';

  panel.innerHTML =
    `<div class="host-top"><div><p class="host-status">${escapeHtml(status)}</p>` +
    `<p class="host-detail">${escapeHtml(detail)}</p></div>` +
    (host.hosting ? `<div class="code-block"><div class="code-label">Code for a new computer</div>` +
      `<div class="code">${code}</div></div>` : '') + `</div>` +
    `<div class="host-controls">` +
    (host.hosting
      ? `<button type="button" class="button quiet" data-host="stop">Stop accepting connections</button>` +
        `<span class="spacer"></span><button type="button" class="link" data-host="code">New code</button>`
      : `<button type="button" class="button" data-host="start">Accept connections</button>`) +
    `</div>` +
    (needs.length ? `<ul class="needs">${needs.join('')}</ul>` : '') + devices;
}

function wireHost() {
  $('host').addEventListener('click', (event) => {
    const target = event.target as HTMLElement;
    const action = target.closest<HTMLElement>('[data-host]')?.dataset.host;
    if (action === 'start') void warp.startHosting();
    if (action === 'stop') void warp.stopHosting();
    if (action === 'code') void warp.newPairingCode();
    const permission = target.closest<HTMLElement>('[data-permission]')?.dataset.permission;
    if (permission) void warp.openPermission(permission as 'screen' | 'accessibility');
    if (target.closest('[data-relaunch]')) void warp.relaunch();
    const device = target.closest<HTMLElement>('[data-forget-device]')?.dataset.forgetDevice;
    if (device) void warp.forgetDevice(device);
  });
}

// ---------------------------------------------------------------------------
// Settings rail

function renderSettings() {
  const settings: PublicSettings = state.settings;
  for (const button of $('mode').querySelectorAll('button')) {
    const on = (button.dataset.value === 'responsive') === settings.responsive;
    button.setAttribute('aria-checked', String(on));
  }
  $('mode-hint').textContent = settings.responsive
    ? 'Up to 120 frames per second, with the shortest delay between your hand and the screen.'
    : 'Up to 240 frames per second, matching each monitor. Adds about two milliseconds in fast motion.';
  $<HTMLInputElement>('quality').value = String(settings.quality);
  for (const id of ['audio', 'muteHost', 'mic', 'swapCtrlCmd', 'nativeViewer', 'steadyWifi', 'launchAtLogin'] as const) {
    $<HTMLInputElement>(id).checked = settings[id];
  }
  $<HTMLInputElement>('muteHost').disabled = !settings.audio;
}

function wireSettings() {
  const save = async (patch: Partial<PublicSettings>) => {
    state.settings = await warp.setSettings(patch);
    renderSettings();
  };
  $('mode').addEventListener('click', (event) => {
    const value = (event.target as HTMLElement).closest<HTMLElement>('button')?.dataset.value;
    if (value) void save({ responsive: value === 'responsive' });
  });
  $('quality').addEventListener('change', () => void save({ quality: Number($<HTMLInputElement>('quality').value) }));
  for (const id of ['audio', 'muteHost', 'mic', 'swapCtrlCmd', 'nativeViewer', 'steadyWifi', 'launchAtLogin'] as const) {
    $(id).addEventListener('change', () => void save({ [id]: $<HTMLInputElement>(id).checked }));
  }
}

// ---------------------------------------------------------------------------
// Updates

function renderUpdate() {
  const box = $('update');
  const update: UpdateState = state.update;
  switch (update.status) {
    case 'ready':
      box.innerHTML = `<span class="state">Version ${escapeHtml(update.version)} is ready</span>` +
        `<button type="button" class="button" id="update-install">Restart to update</button>`;
      $('update-install').addEventListener('click', () => void warp.installUpdate());
      break;
    case 'downloading':
      box.innerHTML = `<span class="state">Downloading ${escapeHtml(update.version)}</span>` +
        `<span class="meter"><i style="width:${update.percent}%"></i></span>`;
      break;
    case 'checking':
      box.innerHTML = `<span class="state">Checking for updates…</span>`;
      break;
    case 'error':
      box.innerHTML = `<span class="state">${escapeHtml(update.message)}</span>` +
        `<button type="button" class="button quiet" id="update-page">Open download page</button>`;
      $('update-page').addEventListener('click', () => void warp.openReleases());
      break;
    case 'unsupported':
      box.innerHTML = `<span class="state">Development build</span>`;
      break;
    default:
      box.innerHTML = `<span class="state">${update.status === 'current' ? 'Up to date' : ''}</span>` +
        `<button type="button" class="button quiet" id="update-check">Check for updates</button>`;
      $('update-check').addEventListener('click', async () => {
        state.update = { status: 'checking' };
        renderUpdate();
        state.update = await warp.checkForUpdates();
        renderUpdate();
      });
  }
}

// ---------------------------------------------------------------------------

let toastTimer: number | null = null;
function toast(message: string) {
  const box = $('toast');
  box.textContent = message;
  box.hidden = false;
  if (toastTimer !== null) clearTimeout(toastTimer);
  toastTimer = window.setTimeout(() => { box.hidden = true; }, 5200);
}

const endings: Record<string, string> = {
  'host-closed': 'The Mac ended the session.',
  'taken-over': 'Another computer connected to the Mac.',
};

async function main() {
  state = await warp.getState();
  document.body.classList.toggle('mac', state.platform === 'darwin');
  // Only a Windows computer has the native viewer to choose.
  $('nativeViewer-row').hidden = state.platform !== 'win32';
  // Only a Mac has the AirDrop link that disturbs its Wi-Fi.
  $('steadyWifi-row').hidden = state.platform !== 'darwin';
  $('device').textContent = state.deviceName;
  $('version').textContent = `Warp ${state.version}`;

  wireHosts();
  wireHost();
  wireSettings();
  renderHost();
  renderStage();
  renderHosts();
  renderSettings();
  renderUpdate();

  warp.onHostState((host) => { state.host = host; renderHost(); });
  warp.onHosts((hosts) => {
    state.hosts = hosts;
    // Typing a code must not be interrupted by a refresh of the list.
    if (!pairing || !document.activeElement?.closest('.digits')) renderHosts();
  });
  warp.onClientState((client: ClientState) => {
    state.client = client;
    if (!client.connected && client.reason && endings[client.reason]) toast(endings[client.reason]);
    renderStage();
  });
  warp.onUpdateState((update) => { state.update = update; renderUpdate(); });
  warp.onSettings((settings) => { state.settings = settings; renderSettings(); });
  window.addEventListener('resize', renderStage);
}

void main();

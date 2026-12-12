// Warp main process. On a Mac it runs the host (native engine + control
// server); on any computer it is the client that connects to a host and opens
// one fullscreen viewer per monitor.

import {
  app, BrowserWindow, ipcMain, Menu, Tray, nativeImage, powerMonitor, screen, shell, powerSaveBlocker } from 'electron';
import { autoUpdater } from 'electron-updater';
import * as crypto from 'crypto';
import * as fs from 'fs';
import * as os from 'os';
import * as path from 'path';
import { Discovery, DiscoveredHost, primaryLanIp, sendWakeOnLan, wakeMacAddresses } from './discovery';
import { HostEngine, hostLog } from './engine';
import {
  ControlHost, PROTOCOL, TrustedClient, generatePairingCode, mediaPortFor,
} from './control';
import { ClientSession, ConnectRequest, localMonitors } from './client';
import { ClipboardSync } from './clipboard-sync';
import { nativeViewerPath } from './native-viewer';
import { SteadyWifi } from './steady-wifi';

const RENDERER = path.join(__dirname, '..', 'renderer');
const RELEASES_URL = 'https://github.com/vixco/warp/releases/latest';
const isMac = process.platform === 'darwin';
const LOOPBACK_TEST = process.argv.includes('--loopback');

// ---------------------------------------------------------------------------
// Chromium switches (the viewer decodes with the GPU and presents at the
// monitor's own refresh rate).

app.commandLine.appendSwitch('autoplay-policy', 'no-user-gesture-required');
app.commandLine.appendSwitch('ignore-gpu-blocklist');
app.commandLine.appendSwitch('enable-zero-copy');

const enableFeatures = ['PlatformHEVCDecoderSupport'];
const disableFeatures: string[] = [];
if (process.platform === 'win32') {
  // Present the newest decoded frame one frame sooner (queue depth 1).
  enableFeatures.push('DXGIWaitableSwapChain:DXGIWaitableSwapChainMaxQueuedFrames/1');
  // A fullscreen viewer on another monitor must keep drawing while a different
  // one has focus; Windows occlusion tracking would pause it.
  disableFeatures.push('CalculateNativeWinOcclusion', 'NvidiaVpSuperResolution', 'NvidiaVpTrueHDR');
}
app.commandLine.appendSwitch('enable-features', enableFeatures.join(','));
if (disableFeatures.length) app.commandLine.appendSwitch('disable-features', disableFeatures.join(','));

// ---------------------------------------------------------------------------
// Settings

interface KnownHost {
  name: string;
  ip: string;
  port: number;
  key?: string;
  macs: string[];
  lastSeen: number;
}

interface Settings {
  deviceId: string;
  port: number;
  pairingCode: string;
  hostingEnabled: boolean;
  launchAtLogin: boolean;
  trusted: Record<string, TrustedClient>;
  hosts: Record<string, KnownHost>;
  /** Favour the shortest delay (about 100 fps) over the monitor's full refresh rate. */
  responsive: boolean;
  quality: number;
  audio: boolean;
  mic: boolean;
  muteHost: boolean;
  swapCtrlCmd: boolean;
  /** Windows: show the picture with warp-viewer.exe instead of a browser window. */
  nativeViewer: boolean;
  /** Mac: pause the AirDrop/AirPlay link while a client is connected. */
  steadyWifi: boolean;
  mainWindowBounds?: { x: number; y: number; width: number; height: number };
}

const settingsFile = () => path.join(app.getPath('userData'), 'settings.json');

function isRecord(value: unknown): value is Record<string, any> {
  return !!value && typeof value === 'object' && !Array.isArray(value);
}

function loadSettings(): Settings {
  let saved: Record<string, any> = {};
  try { saved = JSON.parse(fs.readFileSync(settingsFile(), 'utf8')); } catch { /* first run */ }
  if (!isRecord(saved)) saved = {};
  const code = String(saved.pairingCode || '').replace(/\D/g, '');
  return {
    deviceId: typeof saved.deviceId === 'string' && saved.deviceId.length >= 8
      ? saved.deviceId : crypto.randomUUID(),
    port: Number.isInteger(saved.port) && saved.port > 1023 && saved.port < 65000 ? saved.port : 9750,
    pairingCode: code.length === 6 ? code : generatePairingCode(),
    hostingEnabled: saved.hostingEnabled !== false,
    launchAtLogin: saved.launchAtLogin === true,
    trusted: isRecord(saved.trusted) ? saved.trusted : {},
    hosts: isRecord(saved.hosts) ? saved.hosts : {},
    responsive: saved.responsive === true,
    quality: typeof saved.quality === 'number' ? Math.min(2, Math.max(0.5, saved.quality)) : 1,
    audio: saved.audio !== false,
    mic: saved.mic === true,
    muteHost: saved.muteHost !== false,
    swapCtrlCmd: saved.swapCtrlCmd !== false,
    nativeViewer: saved.nativeViewer !== false,
    steadyWifi: saved.steadyWifi === true,
    mainWindowBounds: isRecord(saved.mainWindowBounds) ? saved.mainWindowBounds as any : undefined,
  };
}

let settings: Settings;
let saveTimer: NodeJS.Timeout | null = null;

function saveSettings() {
  if (saveTimer) clearTimeout(saveTimer);
  saveTimer = setTimeout(() => {
    saveTimer = null;
    try {
      const file = settingsFile();
      fs.mkdirSync(path.dirname(file), { recursive: true });
      fs.writeFileSync(file + '.tmp', JSON.stringify(settings, null, 2));
      fs.renameSync(file + '.tmp', file);
    } catch (error) {
      console.error('settings:', error);
    }
  }, 150);
}

const deviceName = () => os.hostname().replace(/\.(local|lan|home)$/i, '') || 'Computer';

// ---------------------------------------------------------------------------
// State

let mainWindow: BrowserWindow | null = null;
let tray: Tray | null = null;
let isQuitting = false;

const discovery = new Discovery();
const engine = new HostEngine();
let control: ControlHost | null = null;
let hostClient: { id: string; name: string; monitors: number } | null = null;
let hostError = '';
let permissions = { screen: true, accessibility: true };
let micDevice: string | null = null;
let clientState: { connected: boolean; hostName?: string; reason?: string } = { connected: false };

const hostClipboard = new ClipboardSync((clip) => control?.sendClipboard(clip));
const clientClipboard = new ClipboardSync((clip) => session.sendClipboard(clip));

function toMain(channel: string, payload?: unknown) {
  if (mainWindow && !mainWindow.isDestroyed()) mainWindow.webContents.send(channel, payload);
}

// ---------------------------------------------------------------------------
// Hosting (macOS)

function hostState() {
  return {
    available: HostEngine.available(),
    hosting: !!control?.running,
    name: deviceName(),
    ip: primaryLanIp(),
    port: settings.port,
    code: settings.pairingCode,
    client: hostClient,
    error: hostError,
    permissions,
    micDevice,
    devices: Object.entries(settings.trusted).map(([id, c]) => ({ id, name: c.name, lastSeen: c.lastSeen })),
  };
}

function pushHostState() {
  toMain('host-state', hostState());
  refreshTrayMenu();
  syncSteadyWifi();
}

// While a client is connected, the Mac's Wi-Fi is kept to the network alone
// (see steady-wifi.ts), if the user has turned that on.
const steadyWifi = new SteadyWifi((line) => hostLog(line), undefined, undefined, undefined,
  path.join(app.getPath('userData'), 'airdrop-paused'));
function syncSteadyWifi() {
  const wanted = settings.steadyWifi && !!hostClient;
  if (wanted && !steadyWifi.holding) steadyWifi.start();
  else if (!wanted && steadyWifi.holding) void steadyWifi.stop();
}

async function refreshPermissions() {
  if (!engine.running) return;
  const status = await engine.status();
  if (!status) return;
  const changed = status.screen !== permissions.screen ||
    status.accessibility !== permissions.accessibility || status.mic !== micDevice;
  permissions = { screen: status.screen, accessibility: status.accessibility };
  micDevice = status.mic;
  if (changed) pushHostState();
}

let hostingAwake: number | null = null;

async function startHosting(): Promise<{ ok: boolean; error?: string }> {
  if (control?.running) return { ok: true };
  if (!HostEngine.available()) return { ok: false, error: 'Hosting needs a Mac' };
  hostError = '';

  const started = await engine.start(mediaPortFor(settings.port));
  if (!started.ok) {
    hostError = started.error || 'The host engine did not start';
    pushHostState();
    return started;
  }

  const host = new ControlHost({
    port: settings.port,
    hostId: settings.deviceId,
    hostName: deviceName(),
    appVersion: app.getVersion(),
    engine,
    getPairingCode: () => settings.pairingCode,
    getTrusted: () => settings.trusted,
    saveTrusted: (clients) => { settings.trusted = clients; saveSettings(); pushHostState(); },
    onClientChange: (client) => {
      hostClient = client;
      if (client) hostClipboard.start(); else hostClipboard.stop();
      pushHostState();
    },
    onClipboard: (clip) => hostClipboard.apply(clip),
  });
  const listening = await host.start();
  if (!listening.ok) {
    engine.stop();
    hostError = listening.error || 'Could not start listening';
    pushHostState();
    return listening;
  }
  control = host;

  discovery.startAnnouncing(() => {
    const macs = wakeMacAddresses();
    return {
      hostId: settings.deviceId, name: deviceName(), port: settings.port,
      platform: process.platform, displays: 1, mac: macs[0] || '', macs, v: PROTOCOL,
    };
  });
  // While hosting, macOS must not put this app to sleep in the background
  // ("App Nap"): it accepts the connections and keeps the session together.
  if (hostingAwake === null) hostingAwake = powerSaveBlocker.start('prevent-app-suspension');
  settings.hostingEnabled = true;
  saveSettings();
  await refreshPermissions();
  pushHostState();
  return { ok: true };
}

function stopHosting(remember = true) {
  if (hostingAwake !== null) { powerSaveBlocker.stop(hostingAwake); hostingAwake = null; }
  discovery.stopAnnouncing();
  control?.stop();
  control = null;
  engine.stop();
  hostClient = null;
  hostClipboard.stop();
  if (remember) { settings.hostingEnabled = false; saveSettings(); }
  pushHostState();
}

engine.onCrash = () => {
  // The engine exited on its own: bring hosting back up once.
  const wasHosting = !!control;
  control?.stop();
  control = null;
  hostClient = null;
  hostClipboard.stop();
  if (wasHosting && !isQuitting) setTimeout(() => { void startHosting(); }, 1500);
  else pushHostState();
};

// ---------------------------------------------------------------------------
// Client

function findHostKey(request: ConnectRequest): string | undefined {
  if (request.hostId && settings.hosts[request.hostId]?.key) return settings.hosts[request.hostId].key;
  const announced = discovery.getHosts().find((h) => h.ip === request.ip && h.port === request.port);
  if (announced && settings.hosts[announced.hostId]?.key) return settings.hosts[announced.hostId].key;
  return Object.values(settings.hosts).find((h) => h.ip === request.ip && h.port === request.port)?.key;
}

/** What the native viewers report, kept for when something needs looking into. */
const viewerLogFile = () => path.join(app.getPath('userData'), 'viewer.log');
function viewerLog(line: string) {
  try {
    const file = viewerLogFile();
    let size = 0;
    try { size = fs.statSync(file).size; } catch { /* first line */ }
    const text = `${new Date().toISOString()} ${line}\n`;
    if (size > 2_000_000) fs.writeFileSync(file, text); else fs.appendFileSync(file, text);
  } catch { /* the log is a convenience */ }
}

const session = new ClientSession({
  getDevice: () => ({ id: settings.deviceId, name: deviceName() }),
  rendererDir: RENDERER,
  preload: path.join(__dirname, 'preload.js'),
  getKey: findHostKey,
  saveHost: (host) => {
    const previous = settings.hosts[host.hostId];
    const announced = discovery.getHosts().find((h) => h.hostId === host.hostId);
    settings.hosts[host.hostId] = {
      name: host.name, ip: host.ip, port: host.port,
      key: host.key || previous?.key,
      macs: announced?.macs?.length ? announced.macs : previous?.macs || [],
      lastSeen: Date.now(),
    };
    saveSettings();
    pushHosts();
  },
  getPreferences: () => ({
    // In the one-computer self-test the sound would feed back into itself.
    responsive: settings.responsive, quality: settings.quality, audio: settings.audio && !LOOPBACK_TEST,
    mic: settings.mic && !LOOPBACK_TEST, muteHost: settings.muteHost, swapCtrlCmd: settings.swapCtrlCmd,
  }),
  onClipboard: (clip) => clientClipboard.apply(clip),
  nativeViewer: () => (settings.nativeViewer && process.env.WARP_VIEWER !== 'web'
    ? nativeViewerPath(app.isPackaged ? process.resourcesPath : undefined, app.getAppPath()) : null),
  log: viewerLog,
  onState: (state) => {
    clientState = state;
    if (state.connected) {
      clientClipboard.start();
      if (!LOOPBACK_TEST) mainWindow?.hide();
    } else {
      clientClipboard.stop();
      if (!isQuitting) showMainWindow();
    }
    toMain('client-state', clientState);
    refreshTrayMenu();
  },
});

function hostList() {
  const live = new Map(discovery.getHosts().map((h) => [h.hostId, h]));
  const out: any[] = [];
  for (const host of live.values()) {
    if (host.hostId === settings.deviceId && !LOOPBACK_TEST) continue; // this computer
    const known = settings.hosts[host.hostId];
    out.push({
      hostId: host.hostId, name: host.name, ip: host.ip, port: host.port,
      online: true, paired: !!known?.key, canWake: false,
      outdated: host.protocol !== PROTOCOL,
    });
  }
  for (const [hostId, known] of Object.entries(settings.hosts)) {
    if (live.has(hostId) || hostId === settings.deviceId) continue;
    out.push({
      hostId, name: known.name, ip: known.ip, port: known.port,
      online: false, paired: !!known.key, canWake: known.macs.length > 0, outdated: false,
    });
  }
  return out;
}

function pushHosts() {
  toMain('hosts', hostList());
}

// ---------------------------------------------------------------------------
// Updates: every release is published on GitHub; installed apps download it in
// the background and install on restart, or at once from the Update button.

type UpdateState =
  | { status: 'idle' | 'checking' | 'current' | 'unsupported' }
  | { status: 'downloading'; version: string; percent: number }
  | { status: 'ready'; version: string }
  | { status: 'error'; message: string };

let updateState: UpdateState = { status: 'idle' };
let pendingInstall = false;

function setUpdateState(next: UpdateState) {
  updateState = next;
  toMain('update-state', updateState);
  refreshTrayMenu();
}

function setupAutoUpdater() {
  if (!app.isPackaged) { updateState = { status: 'unsupported' }; return; }
  autoUpdater.autoDownload = true;
  autoUpdater.autoInstallOnAppQuit = true;
  autoUpdater.on('checking-for-update', () => {
    if (updateState.status === 'idle' || updateState.status === 'current' || updateState.status === 'error') {
      setUpdateState({ status: 'checking' });
    }
  });
  autoUpdater.on('update-not-available', () => setUpdateState({ status: 'current' }));
  autoUpdater.on('update-available', (info) =>
    setUpdateState({ status: 'downloading', version: info.version, percent: 0 }));
  autoUpdater.on('download-progress', (progress) => {
    if (updateState.status === 'downloading') {
      setUpdateState({ ...updateState, percent: Math.round(progress.percent) });
    }
  });
  autoUpdater.on('update-downloaded', (info) => setUpdateState({ status: 'ready', version: info.version }));
  autoUpdater.on('error', (error) => {
    console.error('update:', error?.message || error);
    if (pendingInstall) { installFallback(); return; }
    if (updateState.status !== 'ready') {
      setUpdateState({ status: 'error', message: 'Could not check for updates' });
    }
  });
  const check = () => { void checkForUpdates(); };
  setTimeout(check, 10_000);
  setInterval(check, 30 * 60 * 1000);
}

async function checkForUpdates() {
  if (!app.isPackaged || updateState.status === 'ready' || updateState.status === 'downloading') return;
  // Never restart-to-update under a running session.
  try { await autoUpdater.checkForUpdates(); } catch { /* reported through the error event */ }
}

function installFallback() {
  if (!pendingInstall) return;
  pendingInstall = false;
  isQuitting = false;
  // The system refused to swap the app in place: hand over the download page.
  void shell.openExternal(RELEASES_URL);
  setUpdateState({ status: 'error', message: 'Install the update from the download page' });
}

function installUpdate() {
  if (updateState.status !== 'ready') return;
  pendingInstall = true;
  isQuitting = true;
  session.disconnect('update');
  stopHosting(false);
  autoUpdater.quitAndInstall(true, true);
  setTimeout(installFallback, 4000);
}

/** Removes leftovers of earlier updates so they cannot pile up on disk. */
function pruneUpdateLeftovers() {
  if (!app.isPackaged) return;
  const dayAgo = Date.now() - 24 * 3600 * 1000;
  const removeOld = (dir: string, match: (name: string) => boolean) => {
    let names: string[] = [];
    try { names = fs.readdirSync(dir); } catch { return; }
    for (const name of names) {
      if (!match(name)) continue;
      const full = path.join(dir, name);
      try {
        if (fs.statSync(full).mtimeMs < dayAgo) fs.rmSync(full, { recursive: true, force: true });
      } catch { /* in use */ }
    }
  };
  if (isMac) {
    const caches = path.join(os.homedir(), 'Library', 'Caches');
    removeOld(path.join(caches, 'nl.tovix.warp.ShipIt'), (name) => name.startsWith('update.'));
    removeOld(path.join(caches, 'warp-updater', 'pending'), () => true);
  } else if (process.env.LOCALAPPDATA) {
    removeOld(path.join(process.env.LOCALAPPDATA, 'warp-updater', 'pending'), () => true);
  }
}

// ---------------------------------------------------------------------------
// Tray, login item, main window

function applyLoginItemSettings() {
  if (!app.isPackaged) return;
  app.setLoginItemSettings({ openAtLogin: settings.launchAtLogin, openAsHidden: true, args: ['--hidden'] });
}

function trayIcon(): Electron.NativeImage {
  const name = isMac ? 'trayTemplate.png' : 'tray.png';
  const image = nativeImage.createFromPath(path.join(app.getAppPath(), 'assets', name));
  if (isMac) image.setTemplateImage(true);
  return image;
}

function refreshTrayMenu() {
  if (!tray) return;
  const hosting = !!control?.running;
  tray.setToolTip(clientState.connected ? `Warp — connected to ${clientState.hostName}`
    : hostClient ? `Warp — ${hostClient.name} is connected` : 'Warp');
  const items: Electron.MenuItemConstructorOptions[] = [
    { label: 'Open Warp', click: () => showMainWindow() },
    { type: 'separator' },
  ];
  if (clientState.connected) {
    items.push({ label: `Disconnect from ${clientState.hostName}`, click: () => session.disconnect('user') });
  }
  if (HostEngine.available()) {
    items.push({
      label: hostClient ? `${hostClient.name} is connected` : hosting ? 'Ready for connections' : 'Not accepting connections',
      enabled: false,
    });
    items.push({
      label: 'Accept connections', type: 'checkbox', checked: hosting,
      click: () => { if (hosting) stopHosting(); else void startHosting(); },
    });
  }
  items.push({
    label: 'Start at login', type: 'checkbox', checked: settings.launchAtLogin,
    click: () => {
      settings.launchAtLogin = !settings.launchAtLogin;
      saveSettings();
      applyLoginItemSettings();
      toMain('settings', publicSettings());
      refreshTrayMenu();
    },
  });
  if (updateState.status === 'ready') {
    items.push({ type: 'separator' });
    items.push({ label: `Restart to update to ${updateState.version}`, click: () => installUpdate() });
  }
  items.push({ type: 'separator' });
  items.push({ label: 'Quit Warp', click: () => { isQuitting = true; app.quit(); } });
  tray.setContextMenu(Menu.buildFromTemplate(items));
}

function boundsAreVisible(b: { x: number; y: number; width: number; height: number }): boolean {
  return screen.getAllDisplays().some((d) => {
    const area = d.workArea;
    const w = Math.min(b.x + b.width, area.x + area.width) - Math.max(b.x, area.x);
    const h = Math.min(b.y + b.height, area.y + area.height) - Math.max(b.y, area.y);
    return w > 120 && h > 120;
  });
}

function showMainWindow() {
  if (mainWindow && !mainWindow.isDestroyed()) {
    mainWindow.show();
    mainWindow.focus();
    return;
  }
  const saved = settings.mainWindowBounds;
  const place = saved && boundsAreVisible(saved) ? { x: saved.x, y: saved.y } : {};
  mainWindow = new BrowserWindow({
    ...place,
    width: 880,
    height: 640,
    minWidth: 720,
    minHeight: 540,
    title: 'Warp',
    show: false,
    autoHideMenuBar: true,
    backgroundColor: '#0c0d10',
    titleBarStyle: isMac ? 'hiddenInset' : 'hidden',
    ...(isMac ? { trafficLightPosition: { x: 18, y: 18 } } : {
      titleBarOverlay: { color: '#0c0d10', symbolColor: '#8b8f98', height: 44 },
    }),
    webPreferences: {
      preload: path.join(__dirname, 'preload.js'),
      contextIsolation: true,
      nodeIntegration: false,
    },
  });
  void mainWindow.loadFile(path.join(RENDERER, 'index.html'));
  mainWindow.once('ready-to-show', () => mainWindow?.show());

  let boundsTimer: NodeJS.Timeout | null = null;
  mainWindow.on('move', () => {
    if (!mainWindow || mainWindow.isDestroyed() || mainWindow.isMinimized()) return;
    const b = mainWindow.getBounds();
    if (boundsTimer) clearTimeout(boundsTimer);
    boundsTimer = setTimeout(() => { settings.mainWindowBounds = b; saveSettings(); }, 400);
  });
  mainWindow.on('show', () => { void refreshPermissions(); });
  mainWindow.on('focus', () => { void refreshPermissions(); });
  // Closing the window frees it completely; Warp stays in the tray and uses
  // next to nothing until it is opened again.
  mainWindow.on('closed', () => { mainWindow = null; });
}

// ---------------------------------------------------------------------------
// IPC

function publicSettings() {
  return {
    launchAtLogin: settings.launchAtLogin,
    responsive: settings.responsive,
    quality: settings.quality,
    audio: settings.audio,
    mic: settings.mic,
    muteHost: settings.muteHost,
    swapCtrlCmd: settings.swapCtrlCmd,
    nativeViewer: settings.nativeViewer,
    steadyWifi: settings.steadyWifi && steadyWifi.allowed,
    port: settings.port,
  };
}

function wireIpc() {
  ipcMain.handle('get-state', () => ({
    platform: process.platform,
    version: app.getVersion(),
    deviceName: deviceName(),
    settings: publicSettings(),
    host: hostState(),
    client: clientState,
    hosts: hostList(),
    update: updateState,
    monitors: localMonitors().map((m) => m.spec),
  }));

  ipcMain.handle('set-settings', async (_e, patch: Record<string, unknown>) => {
    const bool = (key: keyof Settings) => {
      if (typeof patch[key] === 'boolean') (settings as any)[key] = patch[key];
    };
    bool('launchAtLogin'); bool('responsive'); bool('audio'); bool('mic'); bool('muteHost'); bool('swapCtrlCmd'); bool('nativeViewer');
    if (typeof patch.quality === 'number') settings.quality = Math.min(2, Math.max(0.5, patch.quality));
    if (typeof patch.steadyWifi === 'boolean') {
      // Turning it on asks macOS for the one-time permission; without it the
      // switch goes back.
      settings.steadyWifi = patch.steadyWifi && (await steadyWifi.allow()).ok;
      syncSteadyWifi();
    }
    saveSettings();
    applyLoginItemSettings();
    refreshTrayMenu();
    if (clientState.connected) session.sendConfig({ responsive: settings.responsive, quality: settings.quality });
    return publicSettings();
  });

  ipcMain.handle('start-hosting', () => startHosting());
  ipcMain.handle('stop-hosting', () => { stopHosting(); });
  ipcMain.handle('new-pairing-code', () => {
    settings.pairingCode = generatePairingCode();
    saveSettings();
    pushHostState();
  });
  ipcMain.handle('forget-device', (_e, id: string) => {
    delete settings.trusted[String(id)];
    saveSettings();
    pushHostState();
  });
  ipcMain.handle('forget-host', (_e, id: string) => {
    delete settings.hosts[String(id)];
    saveSettings();
    pushHosts();
  });
  ipcMain.handle('open-permission', (_e, which: string) => {
    if (which === 'screen') {
      engine.send('request-screen');
      void shell.openExternal('x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture');
    } else {
      engine.send('request-accessibility');
      void shell.openExternal('x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility');
    }
  });
  ipcMain.handle('relaunch', () => { isQuitting = true; app.relaunch(); app.exit(0); });

  ipcMain.handle('connect', async (_e, request: { hostId?: string; ip: string; port?: number; code?: string }) => {
    const target = {
      hostId: request.hostId ? String(request.hostId) : undefined,
      ip: String(request.ip || '').trim(),
      port: Number(request.port) || 9750,
      code: request.code ? String(request.code) : undefined,
      beside: LOOPBACK_TEST,
      windowed: LOOPBACK_TEST,
    };
    if (!target.ip) return { ok: false, error: 'unreachable' };
    const result = await session.connect(target);
    if (result.error === 'bad-code' || result.error === 'need-code') {
      // A stale key is useless once the host asks for the code again.
      const known = target.hostId ? settings.hosts[target.hostId] : undefined;
      if (known?.key && result.error === 'need-code') { delete known.key; saveSettings(); }
    }
    return result;
  });
  ipcMain.handle('disconnect', () => session.disconnect('user'));
  ipcMain.handle('wake-host', (_e, hostId: string) =>
    sendWakeOnLan(settings.hosts[String(hostId)]?.macs || []));

  ipcMain.handle('check-for-updates', async () => { await checkForUpdates(); return updateState; });
  ipcMain.handle('install-update', () => installUpdate());
  ipcMain.handle('open-releases', () => shell.openExternal(RELEASES_URL));

  // From viewer windows.
  ipcMain.on('viewer-disconnect', (event) => {
    if (session.owns(event.sender)) session.disconnect('user');
  });
  ipcMain.on('viewer-setting', (event, patch: { responsive?: boolean; swapCtrlCmd?: boolean }) => {
    if (!session.owns(event.sender)) return;
    if (typeof patch.responsive === 'boolean') settings.responsive = patch.responsive;
    if (typeof patch.swapCtrlCmd === 'boolean') settings.swapCtrlCmd = patch.swapCtrlCmd;
    saveSettings();
    session.broadcast('viewer-setting', patch, event.sender);
    toMain('settings', publicSettings());
  });
  ipcMain.on('bar-hide', (event) => {
    if (session.owns(event.sender)) session.hideBar();
  });
}

// ---------------------------------------------------------------------------
// App lifecycle

// One Warp per computer: a second launch just brings the first to the front.
if (!app.requestSingleInstanceLock()) {
  app.quit();
} else {
  app.on('second-instance', () => showMainWindow());

  void app.whenReady().then(async () => {
    settings = loadSettings();
    saveSettings();
    if (!isMac) Menu.setApplicationMenu(null);

    wireIpc();
    void steadyWifi.recover();
    pruneUpdateLeftovers();
    discovery.start();
    discovery.onHostsChanged = (_hosts: DiscoveredHost[]) => pushHosts();

    tray = new Tray(trayIcon());
    tray.on('click', () => { if (!isMac) showMainWindow(); });
    refreshTrayMenu();
    applyLoginItemSettings();
    setupAutoUpdater();

    const startHidden = process.argv.includes('--hidden') || app.getLoginItemSettings().wasOpenedAsHidden;
    if (!startHidden) showMainWindow();

    if (isMac) {
      powerMonitor.on('resume', () => { if (settings.hostingEnabled && !control?.running) void startHosting(); });
    }
    if (HostEngine.available() && settings.hostingEnabled) await startHosting();

    if (LOOPBACK_TEST) {
      // Self-test on one Mac: host and client in the same app.
      app.on('web-contents-created', (_event, contents) => {
        contents.on('console-message', (_e, _level, message) => console.log('[page]', message));
      });
      const shots = process.env.WARP_SHOTS;
      if (shots) {
        const capture = (tag: string) => BrowserWindow.getAllWindows().forEach((win, index) => {
          void win.webContents.capturePage().then((image) =>
            fs.writeFileSync(path.join(shots, `${tag}-${index}.png`), image.toPNG()));
        });
        setTimeout(() => capture('a'), 7000);
        setTimeout(() => capture('b'), 11000);
      }
      setTimeout(() => {
        void session.connect({
          ip: '127.0.0.1', port: settings.port, code: settings.pairingCode, beside: true, windowed: true,
        }).then((result) => console.log('loopback:', JSON.stringify(result)));
      }, 1500);
    }

    app.on('activate', () => showMainWindow());
  });

  // Warp lives in the tray; it quits from the tray menu.
  app.on('window-all-closed', () => { /* stay alive */ });

  app.on('before-quit', () => {
    isQuitting = true;
    steadyWifi.stopNow();
    pendingInstall = false;
    session.disconnect('quit');
    stopHosting(false);
    discovery.stop();
    if (saveTimer) {
      clearTimeout(saveTimer);
      try { fs.writeFileSync(settingsFile(), JSON.stringify(settings, null, 2)); } catch { /* ignore */ }
    }
  });
}

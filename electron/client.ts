// The client side of a connection: pair with the host, describe this
// computer's monitors, and open one fullscreen viewer per monitor.

import { BrowserWindow, screen, Display } from 'electron';
import { WebSocket } from 'ws';
import * as path from 'path';
import { PROTOCOL, MAX_MONITORS, ClipboardPayload } from './control';
import type { MonitorSpec } from './engine';

export interface ConnectRequest {
  hostId?: string;
  ip: string;
  port: number;
  code?: string;
  /** Test aid: keep the host's own screen arrangement and add ours beside it. */
  beside?: boolean;
  /** Test aid: show the viewers as ordinary windows on one monitor. */
  windowed?: boolean;
}

export interface ConnectResult {
  ok: boolean;
  /** 'need-code' | 'bad-code' | 'locked' | 'version' | 'unreachable' | ... */
  error?: string;
  message?: string;
  hostName?: string;
  hostId?: string;
}

export interface ClientOptions {
  getDevice: () => { id: string; name: string };
  rendererDir: string;
  preload: string;
  getKey: (request: ConnectRequest) => string | undefined;
  saveHost: (host: { hostId: string; name: string; ip: string; port: number; key?: string }) => void;
  getPreferences: () => {
    responsive: boolean; quality: number; audio: boolean; mic: boolean;
    muteHost: boolean; swapCtrlCmd: boolean;
  };
  onClipboard: (clip: ClipboardPayload) => void;
  onState: (state: { connected: boolean; hostName?: string; reason?: string }) => void;
}

interface LocalMonitor {
  display: Display;
  spec: MonitorSpec;
}

const COMMON_WIDTHS = [1280, 1360, 1366, 1440, 1600, 1680, 1920, 2048, 2560, 2880, 3000, 3200, 3440, 3840, 5120, 6016, 7680];
const COMMON_HEIGHTS = [720, 768, 800, 900, 1024, 1050, 1080, 1200, 1440, 1600, 1800, 1920, 2160, 2400, 2880, 3384, 4320];

/** Windows reports monitors in scaled units rounded to whole numbers, so at a
 *  scale like 110% the pixel size comes back a pixel or two off (2561x1441).
 *  Snap to the standard size it must be, or else to an even number. */
// ponytail: fixed list of standard sizes; an unusual panel within 3 px of one is snapped to it.
export function snapPixels(value: number, common: number[]): number {
  const near = common.find((c) => Math.abs(c - value) <= 3);
  return near ?? Math.round(value / 2) * 2;
}

/** This computer's monitors in physical pixels, at the resolution and refresh
 *  rate the operating system is using for each. */
export function localMonitors(): LocalMonitor[] {
  // Test aid: pretend to have other monitors than this computer really has.
  if (process.env.WARP_TEST_MONITORS) {
    try {
      const specs: MonitorSpec[] = JSON.parse(process.env.WARP_TEST_MONITORS);
      return specs.slice(0, MAX_MONITORS).map((spec) => ({ display: screen.getPrimaryDisplay(), spec }));
    } catch { /* fall through to the real monitors */ }
  }
  const primaryId = screen.getPrimaryDisplay().id;
  const all = screen.getAllDisplays().map((display) => {
    // On Windows the logical bounds of mixed-scaling monitors do not line up
    // in pixels; ask for the real pixel rectangle.
    const rect = process.platform === 'win32'
      ? screen.dipToScreenRect(null, display.bounds)
      : {
          x: Math.round(display.bounds.x * display.scaleFactor),
          y: Math.round(display.bounds.y * display.scaleFactor),
          width: Math.round(display.bounds.width * display.scaleFactor),
          height: Math.round(display.bounds.height * display.scaleFactor),
        };
    return {
      display,
      spec: {
        w: snapPixels(rect.width, COMMON_WIDTHS), h: snapPixels(rect.height, COMMON_HEIGHTS),
        hz: Math.round(display.displayFrequency) || 60,
        x: rect.x, y: rect.y,
        primary: display.id === primaryId,
      },
    };
  });
  // Primary first, then left to right; at most MAX_MONITORS.
  all.sort((a, b) => Number(b.spec.primary) - Number(a.spec.primary) || a.spec.x - b.spec.x);
  return all.slice(0, MAX_MONITORS);
}

export class ClientSession {
  private socket: WebSocket | null = null;
  private windows: BrowserWindow[] = [];
  private hostName = '';
  private closing = false;

  constructor(private options: ClientOptions) {}

  get connected(): boolean { return this.windows.length > 0; }

  connect(request: ConnectRequest): Promise<ConnectResult> {
    this.disconnect('replaced');
    this.closing = false;
    return new Promise((resolve) => {
      let settled = false;
      const finish = (result: ConnectResult) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (!result.ok) this.dropSocket();
        resolve(result);
      };
      const timer = setTimeout(() => finish({ ok: false, error: 'unreachable' }), 25_000);

      const socket = new WebSocket(`ws://${request.ip}:${request.port}`, { handshakeTimeout: 4000 });
      this.socket = socket;
      const send = (message: object) => {
        if (socket.readyState === WebSocket.OPEN) socket.send(JSON.stringify(message));
      };
      const monitors = localMonitors();
      const used = monitors;

      socket.on('open', () => {
        const device = this.options.getDevice();
        send({
          t: 'hello', v: PROTOCOL, id: device.id, name: device.name,
          key: this.options.getKey(request), code: request.code,
        });
      });
      socket.on('error', () => finish({ ok: false, error: 'unreachable' }));
      socket.on('close', () => {
        finish({ ok: false, error: 'unreachable' });
        if (this.socket === socket) this.disconnect('host-closed');
      });
      socket.on('message', (data) => {
        let m: any;
        try { m = JSON.parse(data.toString()); } catch { return; }
        switch (m.t) {
          case 'need-code':
            finish({ ok: false, error: 'need-code', hostName: m.hostName });
            break;
          case 'error':
            finish({ ok: false, error: m.code || 'error', message: m.message || m.hostVersion });
            break;
          case 'welcome': {
            this.hostName = String(m.hostName || 'Mac');
            this.options.saveHost({
              hostId: String(m.hostId), name: this.hostName,
              ip: request.ip, port: request.port, key: m.key,
            });
            const prefs = this.options.getPreferences();
            send({
              t: 'connect', monitors: used.map((u) => u.spec),
              responsive: prefs.responsive, quality: prefs.quality, muteHost: prefs.muteHost,
              placement: request.beside ? 'beside' : undefined,
            });
            break;
          }
          case 'session':
            this.openViewers(request, used, m);
            finish({ ok: true, hostName: this.hostName });
            this.options.onState({ connected: true, hostName: this.hostName });
            break;
          case 'clip':
            this.options.onClipboard({ text: m.text, png: m.png });
            break;
          case 'ended':
            this.disconnect(String(m.reason || 'host-closed'));
            break;
        }
      });
    });
  }

  sendClipboard(clip: ClipboardPayload) {
    if (this.connected && this.socket?.readyState === WebSocket.OPEN) {
      this.socket.send(JSON.stringify({ t: 'clip', ...clip }));
    }
  }

  sendConfig(config: { responsive?: boolean; quality?: number }) {
    if (this.socket?.readyState === WebSocket.OPEN) {
      this.socket.send(JSON.stringify({ t: 'config', ...config }));
    }
  }

  /** Forwards a message to every viewer window (settings changes, etc.). */
  broadcast(channel: string, payload: unknown, except?: Electron.WebContents) {
    for (const win of this.windows) {
      if (!win.isDestroyed() && win.webContents !== except) win.webContents.send(channel, payload);
    }
  }

  owns(contents: Electron.WebContents): boolean {
    return this.windows.some((win) => !win.isDestroyed() && win.webContents === contents);
  }

  disconnect(reason = 'user') {
    if (this.closing) return;
    this.closing = true;
    const wasConnected = this.connected;
    const windows = this.windows;
    this.windows = [];
    for (const win of windows) {
      if (!win.isDestroyed()) win.destroy();
    }
    if (this.socket?.readyState === WebSocket.OPEN) {
      try { this.socket.send(JSON.stringify({ t: 'bye' })); } catch { /* closing */ }
    }
    this.dropSocket();
    this.closing = false;
    if (wasConnected) this.options.onState({ connected: false, reason });
  }

  private dropSocket() {
    const socket = this.socket;
    this.socket = null;
    if (!socket) return;
    socket.removeAllListeners();
    socket.on('error', () => { /* ignore */ });
    try { socket.close(); } catch { /* already closed */ }
  }

  private openViewers(request: ConnectRequest, monitors: LocalMonitor[], session: any) {
    const prefs = this.options.getPreferences();
    const displays: number[] = Array.isArray(session.displays) ? session.displays : [];
    monitors.forEach((monitor, index) => {
      const displayId = displays[index];
      if (!displayId) return;
      const bounds = monitor.display.bounds;
      const win = new BrowserWindow(request.windowed
        ? {
            x: bounds.x + 60 + index * 80, y: bounds.y + 80 + index * 60,
            width: 640, height: Math.round(640 * monitor.spec.h / monitor.spec.w),
            useContentSize: true,
            backgroundColor: '#000000', title: 'Warp',
            webPreferences: this.webPreferences(),
          }
        : {
            x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height,
            fullscreen: true, frame: false, autoHideMenuBar: true,
            backgroundColor: '#000000', title: 'Warp',
            skipTaskbar: !monitor.spec.primary,
            webPreferences: this.webPreferences(),
          });
      win.removeMenu();
      const params = new URLSearchParams({
        host: request.ip,
        port: String(session.mediaPort),
        token: String(session.token),
        display: String(displayId),
        w: String(monitor.spec.w),
        h: String(monitor.spec.h),
        hz: String(monitor.spec.hz),
        primary: monitor.spec.primary ? '1' : '0',
        name: this.hostName,
        input: session.input ? '1' : '0',
        audio: prefs.audio && monitor.spec.primary ? '1' : '0',
        mic: prefs.mic && monitor.spec.primary && session.mic ? '1' : '0',
        responsive: prefs.responsive ? '1' : '0',
        swap: prefs.swapCtrlCmd ? '1' : '0',
        windowed: request.windowed ? '1' : '0',
      });
      void win.loadFile(path.join(this.options.rendererDir, 'viewer.html'), { search: params.toString() });
      // Closing any one screen ends the whole session.
      win.on('closed', () => {
        if (this.windows.includes(win)) this.disconnect('user');
      });
      this.windows.push(win);
    });
    // Keyboard focus starts on the primary monitor.
    const first = this.windows[0];
    if (first && !first.isDestroyed()) first.focus();
  }

  private webPreferences(): Electron.WebPreferences {
    return {
      preload: this.options.preload,
      contextIsolation: true,
      nodeIntegration: false,
      backgroundThrottling: false,
    };
  }
}

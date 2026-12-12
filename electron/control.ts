// The control channel between a Warp client and a Warp host: pairing, the
// monitor layout and the clipboard. Video, audio and input do not pass through
// here; viewers talk to the native engine directly with the token handed out
// below.

import { WebSocketServer, WebSocket } from 'ws';
import * as crypto from 'crypto';
import type { IncomingMessage } from 'http';
import { HostEngine, MonitorSpec } from './engine';

/** Bumped whenever host and client must be updated together. */
export const PROTOCOL = 2;
export const MAX_MONITORS = 5;
export const mediaPortFor = (controlPort: number) => controlPort + 2;

export interface TrustedClient {
  key: string;
  name: string;
  lastSeen: number;
}

export interface ControlHostOptions {
  port: number;
  hostId: string;
  hostName: string;
  appVersion: string;
  engine: HostEngine;
  getPairingCode: () => string;
  getTrusted: () => Record<string, TrustedClient>;
  saveTrusted: (clients: Record<string, TrustedClient>) => void;
  /** A client connected or disconnected. */
  onClientChange: (client: { id: string; name: string; monitors: number } | null) => void;
  onClipboard: (clip: ClipboardPayload) => void;
}

export interface ClipboardPayload {
  text?: string;
  png?: string;
}

export function generatePairingCode(): string {
  return String(crypto.randomInt(0, 1_000_000)).padStart(6, '0');
}

function safeEqual(a: string, b: string): boolean {
  const left = crypto.createHash('sha256').update(String(a)).digest();
  const right = crypto.createHash('sha256').update(String(b)).digest();
  return crypto.timingSafeEqual(left, right);
}

export function sanitizeMonitors(value: unknown): MonitorSpec[] {
  if (!Array.isArray(value)) return [];
  const out: MonitorSpec[] = [];
  for (const raw of value.slice(0, MAX_MONITORS)) {
    const w = Math.round(Number(raw?.w));
    const h = Math.round(Number(raw?.h));
    if (!(w >= 640 && w <= 7680 && h >= 480 && h <= 4320)) continue;
    const hz = Math.min(240, Math.max(24, Math.round(Number(raw?.hz)) || 60));
    out.push({
      w: w - (w % 2), h: h - (h % 2), hz,
      x: Math.round(Number(raw?.x)) || 0,
      y: Math.round(Number(raw?.y)) || 0,
      primary: !!raw?.primary,
    });
  }
  if (out.length && !out.some((m) => m.primary)) out[0].primary = true;
  return out;
}

interface Peer {
  socket: WebSocket;
  ip: string;
  id: string;
  name: string;
  authed: boolean;
  token: string | null;
  alive: boolean;
}

export class ControlHost {
  private server: WebSocketServer | null = null;
  private active: Peer | null = null;
  private failures = new Map<string, { count: number; until: number }>();
  private heartbeat: NodeJS.Timeout | null = null;
  private releaseTimer: NodeJS.Timeout | null = null;

  constructor(private options: ControlHostOptions) {}

  get running(): boolean { return !!this.server; }
  get clientName(): string | null { return this.active?.name ?? null; }

  start(): Promise<{ ok: boolean; error?: string }> {
    return new Promise((resolve) => {
      const server = new WebSocketServer({ port: this.options.port, maxPayload: 24 * 1024 * 1024 });
      server.once('error', (error: any) => {
        resolve({ ok: false, error: error?.code === 'EADDRINUSE'
          ? `Port ${this.options.port} is already in use` : String(error?.message || error) });
      });
      server.once('listening', () => {
        this.server = server;
        server.on('connection', (socket, request) => this.accept(socket, request));
        this.heartbeat = setInterval(() => this.checkAlive(), 5000);
        resolve({ ok: true });
      });
    });
  }

  stop() {
    if (this.heartbeat) clearInterval(this.heartbeat);
    this.heartbeat = null;
    if (this.releaseTimer) clearTimeout(this.releaseTimer);
    this.releaseTimer = null;
    if (this.active) this.endSession(this.active, true);
    for (const socket of this.server?.clients ?? []) socket.terminate();
    this.server?.close();
    this.server = null;
  }

  sendClipboard(clip: ClipboardPayload) {
    if (this.active?.token) this.send(this.active, { t: 'clip', ...clip });
  }

  private send(peer: Peer, message: object) {
    if (peer.socket.readyState === WebSocket.OPEN) peer.socket.send(JSON.stringify(message));
  }

  private accept(socket: WebSocket, request: IncomingMessage) {
    const peer: Peer = {
      socket, ip: request.socket.remoteAddress || '?', id: '', name: 'Unknown',
      authed: false, token: null, alive: true,
    };
    socket.on('pong', () => { peer.alive = true; });
    socket.on('message', (data, isBinary) => {
      if (isBinary) return;
      let message: any;
      try { message = JSON.parse(data.toString()); } catch { return; }
      peer.alive = true;
      void this.handle(peer, message);
    });
    socket.on('close', () => this.endSession(peer, false));
    socket.on('error', () => { /* close follows */ });
    // A socket that never says hello is dropped.
    setTimeout(() => { if (!peer.authed) socket.close(); }, 20_000);
  }

  private async handle(peer: Peer, m: any) {
    if (m.t === 'hello') return this.hello(peer, m);
    if (!peer.authed) return;
    switch (m.t) {
      case 'connect': return this.connect(peer, m);
      case 'clip':
        if (this.active === peer) {
          this.options.onClipboard({
            text: typeof m.text === 'string' ? m.text : undefined,
            png: typeof m.png === 'string' ? m.png : undefined,
          });
        }
        return;
      case 'config':
        this.options.engine.send('config', {
          quality: Number(m.quality) || undefined,
          responsive: typeof m.responsive === 'boolean' ? m.responsive : undefined,
        });
        return;
      case 'bye':
        this.endSession(peer, true);
        return;
    }
  }

  private hello(peer: Peer, m: any) {
    if (Number(m.v) !== PROTOCOL) {
      this.send(peer, { t: 'error', code: 'version', hostVersion: this.options.appVersion });
      peer.socket.close();
      return;
    }
    const lock = this.failures.get(peer.ip);
    if (lock && lock.until > Date.now()) {
      this.send(peer, { t: 'error', code: 'locked', seconds: Math.ceil((lock.until - Date.now()) / 1000) });
      return;
    }

    peer.id = String(m.id || '').slice(0, 64);
    peer.name = String(m.name || 'Unknown').slice(0, 64);
    if (!peer.id) { peer.socket.close(); return; }

    const trusted = this.options.getTrusted();
    const known = trusted[peer.id];
    let newKey: string | undefined;

    if (known && typeof m.key === 'string' && safeEqual(m.key, known.key)) {
      known.lastSeen = Date.now();
      known.name = peer.name;
    } else if (typeof m.code === 'string' && m.code.length > 0) {
      if (!safeEqual(m.code.replace(/\D/g, ''), this.options.getPairingCode())) {
        const entry = this.failures.get(peer.ip) ?? { count: 0, until: 0 };
        entry.count += 1;
        if (entry.count >= 5) { entry.until = Date.now() + 60_000; entry.count = 0; }
        this.failures.set(peer.ip, entry);
        this.send(peer, { t: 'error', code: 'bad-code' });
        return;
      }
      // Paired: from now on this device proves itself with the key instead.
      newKey = crypto.randomBytes(24).toString('hex');
      trusted[peer.id] = { key: newKey, name: peer.name, lastSeen: Date.now() };
    } else {
      this.send(peer, { t: 'need-code', hostName: this.options.hostName });
      return;
    }

    this.failures.delete(peer.ip);
    this.options.saveTrusted(trusted);
    peer.authed = true;
    this.send(peer, {
      t: 'welcome', key: newKey, hostId: this.options.hostId,
      hostName: this.options.hostName, version: this.options.appVersion,
    });
  }

  private async connect(peer: Peer, m: any) {
    const monitors = sanitizeMonitors(m.monitors);
    if (!monitors.length) {
      this.send(peer, { t: 'error', code: 'no-monitors' });
      return;
    }
    // One client at a time: a new connection takes over.
    if (this.active && this.active !== peer) {
      const previous = this.active;
      this.send(previous, { t: 'ended', reason: 'taken-over' });
      this.endSession(previous, previous.id !== peer.id);
      previous.socket.close();
    }
    if (this.releaseTimer) { clearTimeout(this.releaseTimer); this.releaseTimer = null; }
    if (peer.token) this.options.engine.send('revoke', { token: peer.token });

    this.active = peer;
    const engine = this.options.engine;
    engine.send('config', {
      quality: Number(m.quality) || 1,
      responsive: !!m.responsive,
      muteHost: m.muteHost !== false,
    });
    const layout = await engine.request('layout', {
      client: peer.id, monitors, placement: m.placement === 'beside' ? 'beside' : undefined,
    }, 20_000);
    if (this.active !== peer || peer.socket.readyState !== WebSocket.OPEN) return;
    if (!layout.ok) {
      this.send(peer, { t: 'error', code: 'layout', message: layout.error || 'Could not create the displays' });
      this.active = null;
      return;
    }

    const status = await engine.status();
    peer.token = crypto.randomBytes(24).toString('hex');
    engine.send('token', { token: peer.token });
    engine.setDisplayAwake(true);
    this.send(peer, {
      t: 'session',
      token: peer.token,
      mediaPort: mediaPortFor(this.options.port),
      displays: layout.displays,
      input: status?.accessibility ?? false,
      mic: status?.mic ?? null,
    });
    this.options.onClientChange({ id: peer.id, name: peer.name, monitors: monitors.length });
  }

  /** `releaseNow` removes the virtual displays immediately; otherwise they
   *  linger briefly so a reconnect finds every window where it was. */
  private endSession(peer: Peer, releaseNow: boolean) {
    if (peer.token) {
      this.options.engine.send('revoke', { token: peer.token });
      peer.token = null;
    }
    if (this.active !== peer) return;
    this.active = null;
    this.options.engine.setDisplayAwake(false);
    this.options.onClientChange(null);
    const release = () => {
      this.releaseTimer = null;
      if (!this.active) this.options.engine.send('release', { client: peer.id });
    };
    if (this.releaseTimer) clearTimeout(this.releaseTimer);
    if (releaseNow) release();
    else this.releaseTimer = setTimeout(release, 8000);
  }

  private checkAlive() {
    for (const socket of this.server?.clients ?? []) {
      const peer = this.active?.socket === socket ? this.active : null;
      if (peer && !peer.alive) { socket.terminate(); continue; }
      if (peer) peer.alive = false;
      try { socket.ping(); } catch { /* closing */ }
    }
  }
}

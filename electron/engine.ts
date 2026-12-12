// Manages the native host engine (native/mac/engine -> warp-host): the process
// that captures, encodes and serves the stream. Electron only starts it, tells
// it which monitors a client has, and hands out access tokens.

import { spawn, ChildProcess } from 'child_process';
import * as fs from 'fs';
import * as path from 'path';
import { app, powerMonitor } from 'electron';

export interface MonitorSpec {
  w: number;
  h: number;
  hz: number;
  x: number;
  y: number;
  primary: boolean;
}

export interface EngineStatus {
  screen: boolean;
  accessibility: boolean;
  mic: string | null;
  version: number;
}

export class HostEngine {
  private proc: ChildProcess | null = null;
  private pending = new Map<number, (reply: any) => void>();
  private nextId = 1;
  private buffer = '';
  private systemAwake: ChildProcess | null = null;
  private displayAwake: ChildProcess | null = null;

  /** Called for unsolicited engine events ({ev: 'sessions', ...}). */
  onEvent: ((event: any) => void) | null = null;
  /** Called when the engine exits without having been stopped. */
  onCrash: (() => void) | null = null;

  static binaryPath(): string {
    return app.isPackaged
      ? path.join(process.resourcesPath, 'native', 'warp-host')
      : path.join(app.getAppPath(), 'native', 'bin', 'warp-host');
  }

  static available(): boolean {
    return process.platform === 'darwin' && fs.existsSync(HostEngine.binaryPath());
  }

  get running(): boolean {
    return !!this.proc;
  }

  async start(mediaPort: number): Promise<{ ok: boolean; error?: string }> {
    if (this.proc) return { ok: true };
    if (!HostEngine.available()) return { ok: false, error: 'The host engine is missing from this build' };

    const proc = spawn(HostEngine.binaryPath(), [], { stdio: ['pipe', 'pipe', 'pipe'] });
    this.proc = proc;
    this.buffer = '';
    proc.stdout!.setEncoding('utf8');
    proc.stdout!.on('data', (chunk: string) => this.consume(chunk));
    proc.stderr!.on('data', (chunk) => console.error('[engine]', String(chunk).trimEnd()));
    proc.on('exit', () => {
      const unexpected = this.proc === proc;
      if (unexpected) this.proc = null;
      for (const resolve of this.pending.values()) resolve({ ok: false, error: 'engine stopped' });
      this.pending.clear();
      this.setDisplayAwake(false);
      this.stopSystemAwake();
      if (unexpected) this.onCrash?.();
    });
    proc.stdin!.on('error', () => { /* engine went away; exit handler cleans up */ });

    const reply = await this.request('start', { port: mediaPort }, 8000);
    if (!reply.ok) {
      this.stop();
      return { ok: false, error: reply.error || 'The host engine did not start' };
    }
    this.startSystemAwake(proc.pid!);
    this.clientConnected = false;
    this.updateLidGuard();
    return { ok: true };
  }

  stop() {
    const proc = this.proc;
    this.proc = null;
    this.setDisplayAwake(false);
    this.stopSystemAwake();
    if (!proc) return;
    // Closing stdin makes the engine exit, which also removes its displays.
    try { proc.stdin!.end(); } catch { /* already gone */ }
    setTimeout(() => { try { proc.kill(); } catch { /* already gone */ } }, 800);
  }

  send(cmd: string, extra: object = {}) {
    if (!this.proc) return;
    try { this.proc.stdin!.write(JSON.stringify({ cmd, ...extra }) + '\n'); } catch { /* gone */ }
  }

  request(cmd: string, extra: object = {}, timeoutMs = 15000): Promise<any> {
    if (!this.proc) return Promise.resolve({ ok: false, error: 'engine not running' });
    const id = this.nextId++;
    return new Promise((resolve) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        resolve({ ok: false, error: 'engine timed out' });
      }, timeoutMs);
      this.pending.set(id, (reply) => { clearTimeout(timer); resolve(reply); });
      this.send(cmd, { ...extra, id });
    });
  }

  async status(): Promise<EngineStatus | null> {
    const reply = await this.request('status', {}, 3000);
    return reply.ok ? reply as EngineStatus : null;
  }

  private consume(chunk: string) {
    this.buffer += chunk;
    let newline: number;
    while ((newline = this.buffer.indexOf('\n')) >= 0) {
      const line = this.buffer.slice(0, newline);
      this.buffer = this.buffer.slice(newline + 1);
      if (!line) continue;
      let message: any;
      try { message = JSON.parse(line); } catch { continue; }
      if (typeof message.id === 'number' && this.pending.has(message.id)) {
        const resolve = this.pending.get(message.id)!;
        this.pending.delete(message.id);
        resolve(message);
      } else if (message.ev === 'log') {
        console.log('[engine]', message.msg);
      } else {
        this.onEvent?.(message);
      }
    }
  }

  // Keep the Mac reachable while it hosts (also with the lid closed on AC
  // power). The display is only held awake while someone is actually connected.
  private startSystemAwake(pid: number) {
    this.stopSystemAwake();
    try {
      this.systemAwake = spawn('/usr/bin/caffeinate', ['-ims', '-w', String(pid)], { stdio: 'ignore' });
      this.systemAwake.on('error', () => { this.systemAwake = null; });
    } catch { /* best effort */ }
  }

  private stopSystemAwake() {
    try { this.systemAwake?.kill(); } catch { /* gone */ }
    this.systemAwake = null;
  }

  // Closing the lid must change nothing: the engine keeps the Mac awake and
  // moves everything to the client's screens. Always while someone is
  // connected; with nobody connected only on mains power, so a MacBook put in
  // a bag on battery still goes to sleep.
  private clientConnected = false;
  private powerHooked = false;

  private updateLidGuard() {
    if (!this.proc) return;
    if (!this.powerHooked) {
      this.powerHooked = true;
      powerMonitor.on('on-ac', () => this.updateLidGuard());
      powerMonitor.on('on-battery', () => this.updateLidGuard());
    }
    let onBattery = false;
    try { onBattery = powerMonitor.isOnBatteryPower(); } catch { /* assume mains */ }
    this.send('power', { lid: this.clientConnected || !onBattery });
  }

  setDisplayAwake(on: boolean) {
    this.clientConnected = on;
    this.updateLidGuard();
    if (!on) {
      try { this.displayAwake?.kill(); } catch { /* gone */ }
      this.displayAwake = null;
      return;
    }
    if (this.displayAwake || !this.proc) return;
    try {
      this.displayAwake = spawn('/usr/bin/caffeinate', ['-du', '-w', String(this.proc.pid)], { stdio: 'ignore' });
      this.displayAwake.on('exit', () => { this.displayAwake = null; });
      this.displayAwake.on('error', () => { this.displayAwake = null; });
    } catch { /* best effort */ }
  }
}

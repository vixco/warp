// The native Windows viewer (native/win/viewer, warp-viewer.exe): one process
// per monitor that decodes with the graphics card and puts every frame on the
// monitor the moment it is ready, without the browser's compositor in between.
// This file finds it, starts it and speaks its line-by-line JSON.

import { ChildProcess, spawn } from 'child_process';
import * as fs from 'fs';
import * as path from 'path';

export interface NativeViewerSpec {
  host: string;
  port: number;
  token: string;
  display: number;
  /** The monitor to cover, in physical pixels. */
  rect: { x: number; y: number; width: number; height: number };
  primary: boolean;
  name: string;
  input: boolean;
  responsive: boolean;
  swapCtrlCmd: boolean;
}

export interface NativeViewerEvent {
  ev: string;
  [key: string]: unknown;
}

/** Where the viewer is, or null when this computer has none: an installed
 *  app carries it in its resources, a checkout has it where cargo left it. */
export function nativeViewerPath(
  resourcesPath: string | undefined, appRoot: string, platform: string = process.platform,
  exists: (file: string) => boolean = fs.existsSync,
): string | null {
  if (platform !== 'win32') return null;
  const candidates = [
    resourcesPath ? path.join(resourcesPath, 'native', 'warp-viewer.exe') : '',
    path.join(appRoot, 'native', 'bin', 'warp-viewer.exe'),
    path.join(appRoot, 'native', 'win', 'viewer', 'target', 'release', 'warp-viewer.exe'),
  ];
  return candidates.find((file) => file && exists(file)) ?? null;
}

/** The command line for one monitor. The session token is not on it (other
 *  programs can read command lines); it travels in the environment. */
export function nativeViewerArgs(spec: NativeViewerSpec): string[] {
  const args = [
    '--host', spec.host,
    '--port', String(spec.port),
    '--display', String(spec.display),
    '--rect', [spec.rect.x, spec.rect.y, spec.rect.width, spec.rect.height].map(Math.round).join(','),
    '--name', spec.name,
  ];
  if (spec.primary) args.push('--primary', '--focus');
  if (spec.input) args.push('--input');
  if (spec.responsive) args.push('--responsive');
  if (spec.swapCtrlCmd) args.push('--swap');
  return args;
}

export interface NativeViewerHandlers {
  onEvent: (event: NativeViewerEvent) => void;
  /** `code` 0: the session is over. Anything else, or `error`: the viewer
   *  could not do its job. Not called after `stop()`. */
  onExit: (code: number | null, error?: string) => void;
}

export class NativeViewer {
  private child: ChildProcess | null = null;
  private stopped = false;
  private exited = false;

  constructor(readonly spec: NativeViewerSpec, private handlers: NativeViewerHandlers) {}

  start(exe: string) {
    let child: ChildProcess;
    try {
      child = spawn(exe, nativeViewerArgs(this.spec), {
        env: { ...process.env, WARP_TOKEN: this.spec.token },
        stdio: ['pipe', 'pipe', 'pipe'],
        windowsHide: false,
      });
    } catch (error) {
      this.finish(null, String((error as Error)?.message || error));
      return;
    }
    this.child = child;
    let pending = '';
    child.stdout?.setEncoding('utf8');
    child.stdout?.on('data', (chunk: string) => {
      pending += chunk;
      let newline: number;
      while ((newline = pending.indexOf('\n')) >= 0) {
        const line = pending.slice(0, newline).trim();
        pending = pending.slice(newline + 1);
        if (!line) continue;
        try {
          const event = JSON.parse(line);
          if (event && typeof event.ev === 'string' && !this.stopped) this.handlers.onEvent(event);
        } catch { /* not ours */ }
      }
    });
    child.stderr?.setEncoding('utf8');
    child.stderr?.on('data', (chunk: string) => {
      if (!this.stopped) this.handlers.onEvent({ ev: 'log', msg: chunk.trim() });
    });
    child.stdin?.on('error', () => { /* it went away */ });
    child.on('error', (error) => this.finish(null, error.message));
    child.on('exit', (code) => this.finish(code));
  }

  private finish(code: number | null, error?: string) {
    if (this.exited) return;
    this.exited = true;
    if (!this.stopped) this.handlers.onExit(code, error);
  }

  send(command: object) {
    const stdin = this.child?.stdin;
    if (!stdin || stdin.destroyed || this.exited) return;
    try { stdin.write(JSON.stringify(command) + '\n'); } catch { /* it went away */ }
  }

  /** Ends the viewer; `onExit` is not called for this. */
  stop() {
    if (this.stopped) return;
    this.stopped = true;
    const child = this.child;
    if (!child || this.exited) return;
    this.send({ cmd: 'quit' });
    try { child.stdin?.end(); } catch { /* closing */ }
    setTimeout(() => { if (!this.exited) { try { child.kill(); } catch { /* gone */ } } }, 600).unref?.();
  }
}

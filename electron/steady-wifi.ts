// Steady Wi-Fi while someone is connected.
//
// A Mac's Wi-Fi radio also serves AirDrop, AirPlay and Handoff (Apple calls
// that link AWDL). While it is up, the radio leaves the network's channel for
// about 90 ms every 1.05 seconds, and nothing gets in or out meanwhile.
// Measured on a MacBook Air to its router, a round trip every 10 ms: median
// 5 ms, but 99 % only under 88 ms, a stall once a second. With AWDL down:
// 99 % under 12 ms. For a remote desktop that is the difference between a
// picture that hitches every second and one that does not.
//
// Taking that link down needs root. The user allows exactly that once (one
// password prompt from macOS), by way of a sudoers rule that permits two
// commands and nothing else: `ifconfig awdl0 down` and `ifconfig awdl0 up`.
// Warp takes the link down when a client connects, keeps it down (macOS
// brings it back when something asks for AirDrop) and puts it back up when
// the client leaves.

import { execFile, spawnSync } from 'child_process';
import * as fs from 'fs';
import * as os from 'os';

const IFCONFIG = '/sbin/ifconfig';
export const RULE_FILE = '/etc/sudoers.d/warp-awdl';

/** The one line of the rule, or null for a user name that cannot be written safely. */
export function sudoersLine(user: string): string | null {
  if (!/^[A-Za-z0-9_][A-Za-z0-9._-]{0,63}$/.test(user)) return null;
  return `${user} ALL=(root) NOPASSWD: ${IFCONFIG} awdl0 down, ${IFCONFIG} awdl0 up`;
}

/** Run as root, once: writes the rule, but only if sudo itself accepts it
 *  (a broken file there would lock the user out of sudo). */
export function installScript(line: string): string {
  return 't=$(/usr/bin/mktemp /tmp/warp-awdl.XXXXXX) && ' +
    `printf '%s\\n' '${line}' > "$t" && ` +
    '/usr/sbin/visudo -cf "$t" >/dev/null && /usr/sbin/chown root:wheel "$t" && /bin/chmod 440 "$t" && ' +
    `/bin/mv -f "$t" ${RULE_FILE}`;
}

/** `do shell script` with the administrator prompt macOS shows itself. */
export function appleScript(shell: string, prompt: string): string {
  const quote = (text: string) => '"' + text.replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"';
  return `do shell script ${quote(shell)} with prompt ${quote(prompt)} with administrator privileges`;
}

type Run = (file: string, args: string[], timeoutMs: number) => Promise<{ code: number; out: string }>;

const run: Run = (file, args, timeoutMs) => new Promise((resolve) => {
  execFile(file, args, { timeout: timeoutMs, encoding: 'utf8' }, (error, stdout, stderr) => {
    const code = error ? (typeof (error as any).code === 'number' ? (error as any).code : 1) : 0;
    resolve({ code, out: String(stdout || '') + String(stderr || '') });
  });
});

export class SteadyWifi {
  private timer: NodeJS.Timeout | null = null;
  /** True while the link is down because of us. */
  private took = false;
  private warned = false;

  constructor(
    private log: (line: string) => void = () => {},
    private exec: Run = run,
    private platform: string = process.platform,
    private ruleExists: () => boolean = () => fs.existsSync(RULE_FILE),
    /** A file that exists while the link is down because of us, so a Warp
     *  that crashed meanwhile puts AirDrop back the next time it opens. */
    private marker: string | null = null,
  ) {}

  private mark(on: boolean) {
    if (!this.marker) return;
    try { if (on) fs.writeFileSync(this.marker, ''); else fs.rmSync(this.marker, { force: true }); } catch { /* not vital */ }
  }

  /** At launch: undo what an earlier Warp left behind. */
  async recover() {
    if (!this.marker || !this.allowed || !fs.existsSync(this.marker)) return;
    if (await this.set(true)) this.log('steady Wi-Fi: AirDrop link back up (left down by an earlier run)');
    this.mark(false);
  }

  /** While quitting, when there is no time left to wait for an answer. */
  stopNow() {
    if (this.timer) { clearInterval(this.timer); this.timer = null; }
    if (!this.took) return;
    this.took = false;
    spawnSync('/usr/bin/sudo', ['-n', IFCONFIG, 'awdl0', 'up'], { timeout: 3000 });
    this.mark(false);
  }

  get supported(): boolean { return this.platform === 'darwin'; }

  /** The user has given the one-time permission. */
  get allowed(): boolean { return this.supported && this.ruleExists(); }

  /** Asks macOS for an administrator's password and writes the rule. */
  async allow(): Promise<{ ok: boolean; error?: string }> {
    if (!this.supported) return { ok: false, error: 'Only on a Mac' };
    if (this.allowed) return { ok: true };
    const line = sudoersLine(os.userInfo().username);
    if (!line) return { ok: false, error: 'This user name cannot be used in the rule' };
    const script = appleScript(installScript(line),
      'Warp wants to pause AirDrop and AirPlay to this Mac while someone is connected, so the Wi-Fi stays steady.');
    const result = await this.exec('/usr/bin/osascript', ['-e', script], 120_000);
    if (result.code !== 0) {
      return { ok: false, error: /cancel/i.test(result.out) ? 'Cancelled' : (result.out.trim() || 'Not allowed') };
    }
    return this.allowed ? { ok: true } : { ok: false, error: 'The rule was not written' };
  }

  private async active(): Promise<boolean> {
    const result = await this.exec(IFCONFIG, ['awdl0'], 3000);
    return result.code === 0 && /status:\s*active/.test(result.out);
  }

  private async set(up: boolean): Promise<boolean> {
    const result = await this.exec('/usr/bin/sudo', ['-n', IFCONFIG, 'awdl0', up ? 'up' : 'down'], 5000);
    return result.code === 0;
  }

  private async hold() {
    if (!(await this.active()) || !this.timer) return;
    if (await this.set(false)) {
      if (!this.took) { this.log('steady Wi-Fi: AirDrop link paused for this session'); this.mark(true); }
      this.took = true;
    } else if (!this.warned) {
      this.warned = true;
      this.log('steady Wi-Fi: could not pause the AirDrop link (permission missing?)');
    }
  }

  /** A client connected: take the link down and keep it down. */
  start() {
    if (!this.allowed || this.timer) return;
    this.warned = false;
    void this.hold();
    this.timer = setInterval(() => { void this.hold(); }, 5000);
  }

  /** The client left (or Warp quits): AirDrop works again. */
  async stop() {
    if (this.timer) { clearInterval(this.timer); this.timer = null; }
    if (!this.took) return;
    this.took = false;
    if (await this.set(true)) this.log('steady Wi-Fi: AirDrop link back up');
    this.mark(false);
  }

  get holding(): boolean { return this.timer !== null; }
}

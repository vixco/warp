// Sound. The Mac's audio arrives as plain PCM in 20 ms packets. They never
// arrive evenly: the Mac itself hands them out in a slightly uneven rhythm, the
// network adds its own delays, and the two computers' sound clocks do not run
// at exactly the same speed. The player below keeps just enough sound waiting
// to ride that out, measures how uneven the arrival really is, and makes every
// correction inaudible (a fraction of a percent of speed, or a short fade)
// instead of cutting the sound, which is heard as a crackle.

/** Runs on the audio thread. Also holds the microphone tap. */
export const AUDIO_WORKLET = `
class WarpPlayer extends AudioWorkletProcessor {
  constructor() {
    super();
    this.size = 131072; this.mask = this.size - 1;
    this.left = new Float32Array(this.size); this.right = new Float32Array(this.size);
    this.write = 0;         // frames received so far
    this.read = 0;          // position being played, may sit between two frames
    this.playing = false;
    this.gain = 0;          // rises from 0 to 1 after a start
    this.fade = 0; this.fadeFrom = 0;
    this.level = 0;         // frames waiting, smoothed
    this.steering = false;
    this.packet = 960;
    this.target = 2400;     // frames to keep waiting
    this.received = 0; this.windows = []; this.stalledAt = -1;
    this.underruns = 0; this.skips = 0; this.quanta = 0;
    this.port.onmessage = (e) => {
      const d = e.data;
      if (d && d.byteLength) this.push(d);
      else if (d && d.port) d.port.onmessage = (m) => this.push(m.data);
      else if (d && d.reset) { this.windows.length = 0; this.stalledAt = -1; this.playing = false; this.read = this.write; }
    };
  }

  // How uneven is the arrival? Each packet is compared with the moment it
  // would have arrived on a perfectly even stream; the spread of the last
  // half minute is what the buffer has to cover.
  measure(frames) {
    const now = currentTime;
    const offset = now - this.received / sampleRate;
    this.received += frames;
    this.packet += (frames - this.packet) * 0.1;
    let min = Infinity, max = -Infinity;
    for (const x of this.windows) { if (x.min < min) min = x.min; if (x.max > max) max = x.max; }
    if (this.windows.length) {
      const late = offset - min;
      if (late < -0.15 || (this.stalledAt >= 0 && now - this.stalledAt > 1)) {
        // The stream or this output paused: what was measured no longer applies.
        this.windows.length = 0; this.stalledAt = -1; min = Infinity; max = -Infinity;
      } else if (this.stalledAt >= 0) {
        if (late > max - min + 0.005) return;
        this.stalledAt = -1;
      } else if (late > 0.15) {
        // A hold-up longer than any sensible buffer: it costs one gap, and
        // keeping that much sound waiting from now on would only add delay.
        this.stalledAt = now;
        return;
      }
    }
    const second = Math.floor(now);
    const w = this.windows[this.windows.length - 1];
    if (!w || w.second !== second) {
      this.windows.push({ second, min: offset, max: offset });
      if (this.windows.length > 30) this.windows.shift();
    } else {
      if (offset < w.min) w.min = offset;
      if (offset > w.max) w.max = offset;
    }
    if (offset < min) min = offset;
    if (offset > max) max = offset;
    const spread = (max - min) * sampleRate;
    this.target = Math.min(7200, Math.max(1440, Math.round(spread + this.packet / 2 + 496)));
  }

  push(buffer) {
    if (!buffer || !(buffer.byteLength >= 12)) return;
    const pcm = new Int16Array(buffer, 8, (buffer.byteLength - 8) >> 1);
    const frames = pcm.length >> 1;
    this.measure(frames);
    let w = this.write & this.mask;
    for (let i = 0; i < frames; i++) {
      this.left[w] = pcm[i * 2] / 32768; this.right[w] = pcm[i * 2 + 1] / 32768;
      w = (w + 1) & this.mask;
    }
    this.write += frames;
  }

  process(_inputs, outputs) {
    const out = outputs[0]; const L = out[0]; const R = out.length > 1 ? out[1] : null;
    const n = L.length; const mask = this.mask; const left = this.left; const right = this.right;
    let waiting = this.write - this.read;

    if (++this.quanta >= 375) {
      this.quanta = 0;
      this.port.postMessage({ waiting: Math.round(waiting), target: this.target, underruns: this.underruns, skips: this.skips });
    }

    if (!this.playing) {
      // Starting happens right after a packet came in, when the buffer is at
      // its fullest: half a packet above what it will hold on average.
      const full = this.target + Math.round(this.packet / 2);
      if (waiting < full) return true;
      this.read = this.write - full;
      waiting = full;
      this.playing = true; this.gain = 0; this.fade = 0;
      this.level = this.target; this.steering = false;
    } else if (waiting > this.target + Math.max(4800, this.target)) {
      // A stall delivered its backlog all at once: cross-fade to the present
      // rather than play everything late from now on.
      if (waiting < this.size - 4096) { this.fadeFrom = Math.round(this.read); this.fade = 240; }
      else { this.gain = 0; this.fade = 0; }
      this.read = this.write - this.target;
      this.level = this.target; this.steering = false; this.skips++;
      waiting = this.target;
    }

    // Hold the waiting sound at the target by playing a fraction of a percent
    // faster or slower. Untouched (exact samples) while it is close enough.
    this.level += (waiting - this.level) * 0.004;
    const error = this.level - this.target;
    if (!this.steering) { if (error > 384 || error < -384) this.steering = true; }
    else if (error < 96 && error > -96) { this.steering = false; this.read = Math.round(this.read); }
    const rate = this.steering ? 1 + Math.max(-0.008, Math.min(0.008, error / 96000)) : 1;

    if (waiting < n * rate + 3) {
      // Ran dry: fade what is left to silence, then wait for the buffer to refill.
      const rest = Math.min(n, Math.max(0, Math.floor(waiting) - 2));
      const base = Math.floor(this.read);
      for (let i = 0; i < rest; i++) {
        const g = this.gain * (1 - (i + 1) / rest); const p = (base + i) & mask;
        L[i] = left[p] * g; if (R) R[i] = right[p] * g;
      }
      this.read = this.write; this.playing = false; this.underruns++;
      return true;
    }

    let pos = this.read; let gain = this.gain;
    for (let i = 0; i < n; i++) {
      const base = Math.floor(pos); const t = pos - base;
      let l, r;
      if (t === 0) { const p = base & mask; l = left[p]; r = right[p]; }
      else {
        const a = (base - 1) & mask, b = base & mask, c = (base + 1) & mask, d = (base + 2) & mask;
        l = ((((left[d] - left[a]) * 0.5 + (left[b] - left[c]) * 1.5) * t
          + (left[a] - 2.5 * left[b] + 2 * left[c] - 0.5 * left[d])) * t + (left[c] - left[a]) * 0.5) * t + left[b];
        r = ((((right[d] - right[a]) * 0.5 + (right[b] - right[c]) * 1.5) * t
          + (right[a] - 2.5 * right[b] + 2 * right[c] - 0.5 * right[d])) * t + (right[c] - right[a]) * 0.5) * t + right[b];
      }
      if (this.fade > 0) {
        const w = this.fade / 240; const q = this.fadeFrom & mask;
        l = l * (1 - w) + left[q] * w; r = r * (1 - w) + right[q] * w;
        this.fadeFrom++; this.fade--;
      }
      if (gain < 1) { gain = Math.min(1, gain + 1 / 240); l *= gain; r *= gain; }
      L[i] = l; if (R) R[i] = r;
      pos += rate;
    }
    this.read = pos; this.gain = gain;
    return true;
  }
}
registerProcessor('warp-player', WarpPlayer);

class WarpMic extends AudioWorkletProcessor {
  constructor() { super(); this.buffer = new Int16Array(480); this.fill = 0; }
  process(inputs) {
    const input = inputs[0] && inputs[0][0];
    if (!input) return true;
    for (let i = 0; i < input.length; i++) {
      this.buffer[this.fill++] = Math.max(-32768, Math.min(32767, Math.round(input[i] * 32767)));
      if (this.fill === this.buffer.length) { this.port.postMessage(this.buffer.slice().buffer); this.fill = 0; }
    }
    return true;
  }
}
registerProcessor('warp-mic', WarpMic);
`;

/** Runs on its own thread: the sound's connection to the Mac. Packets go
 *  straight from here to the audio thread, so a busy picture never holds up
 *  the sound. */
export const AUDIO_SOCKET = `
let ws = null, out = null, url = '', token = '', stopped = false;
function open() {
  if (stopped) return;
  ws = new WebSocket(url);
  ws.binaryType = 'arraybuffer';
  ws.onopen = () => ws.send(JSON.stringify({ t: 'audio', token }));
  ws.onmessage = (e) => {
    const d = e.data;
    if (!out || typeof d === 'string' || d.byteLength < 12 || new Uint8Array(d, 0, 1)[0] !== 2) return;
    out.postMessage(d, [d]);
  };
  ws.onclose = () => { ws = null; if (!stopped) setTimeout(open, 1500); };
}
onmessage = (e) => {
  const m = e.data;
  if (m.start) { url = m.url; token = m.token; out = m.port || null; open(); }
  else if (m.stop) { stopped = true; if (ws) ws.close(); }
  else if (m.mic && ws && ws.readyState === 1 && ws.bufferedAmount < 64000) ws.send(m.mic);
};
`;

export interface AudioStats { waiting: number; target: number; underruns: number; skips: number }

export interface AudioOptions {
  host: string;
  port: number;
  token: string;
  /** Play the Mac's sound here. */
  play: boolean;
  /** Send this computer's microphone to the Mac. */
  mic: boolean;
  onStats?: (stats: AudioStats) => void;
}

/** Starts sound in both directions; returns a function that ends it. */
export async function startAudio(options: AudioOptions): Promise<() => void> {
  const audio = new AudioContext({ sampleRate: 48000, latencyHint: 'interactive' });
  const blobUrl = (code: string) => URL.createObjectURL(new Blob([code], { type: 'application/javascript' }));
  await audio.audioWorklet.addModule(blobUrl(AUDIO_WORKLET));
  const player = new AudioWorkletNode(audio, 'warp-player', { numberOfInputs: 0, outputChannelCount: [2] });
  player.connect(audio.destination);
  player.port.onmessage = (event) => options.onStats?.(event.data as AudioStats);

  const resume = () => { if (audio.state !== 'running') void audio.resume(); };
  window.addEventListener('pointerdown', resume);
  window.addEventListener('keydown', resume);
  // Sound that piled up while the output was paused must not be played late.
  audio.onstatechange = () => { if (audio.state === 'running') player.port.postMessage({ reset: true }); };
  resume();

  const socket = new Worker(blobUrl(AUDIO_SOCKET));
  const channel = new MessageChannel();
  player.port.postMessage({ port: channel.port1 }, [channel.port1]);
  socket.postMessage(
    { start: true, url: `ws://${options.host}:${options.port}`, token: options.token, port: options.play ? channel.port2 : null },
    options.play ? [channel.port2] : [],
  );

  if (options.mic) {
    try {
      const stream = await navigator.mediaDevices.getUserMedia({
        audio: { echoCancellation: true, noiseSuppression: true, channelCount: 1, sampleRate: 48000 },
      });
      const source = audio.createMediaStreamSource(stream);
      const mic = new AudioWorkletNode(audio, 'warp-mic', { numberOfOutputs: 0 });
      mic.port.onmessage = (event) => {
        const pcm = new Uint8Array(event.data as ArrayBuffer);
        const packet = new Uint8Array(4 + pcm.length);
        packet[0] = 3;
        packet.set(pcm, 4);
        socket.postMessage({ mic: packet.buffer }, [packet.buffer]);
      };
      source.connect(mic);
    } catch (error) {
      console.warn('microphone unavailable:', error);
    }
  }

  return () => {
    socket.postMessage({ stop: true });
    void audio.close();
  };
}

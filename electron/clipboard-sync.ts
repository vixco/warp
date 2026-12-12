// Keeps the clipboards of the two computers in step while connected: text and
// images, in both directions.

import { clipboard, nativeImage } from 'electron';
import * as crypto from 'crypto';
import type { ClipboardPayload } from './control';

const MAX_IMAGE_BYTES = 12 * 1024 * 1024;

export class ClipboardSync {
  private timer: NodeJS.Timeout | null = null;
  private lastText = '';
  private lastImage = '';

  constructor(private send: (clip: ClipboardPayload) => void) {}

  start() {
    if (this.timer) return;
    // Whatever is on the clipboard now is not news.
    this.lastText = clipboard.readText();
    this.lastImage = this.imageSignature();
    this.timer = setInterval(() => this.poll(), 500);
  }

  stop() {
    if (this.timer) clearInterval(this.timer);
    this.timer = null;
  }

  /** Applies a clipboard that arrived from the other computer. */
  apply(clip: ClipboardPayload) {
    if (typeof clip.text === 'string' && clip.text.length) {
      this.lastText = clip.text;
      clipboard.writeText(clip.text);
    } else if (typeof clip.png === 'string' && clip.png.length && clip.png.length < MAX_IMAGE_BYTES * 1.4) {
      const image = nativeImage.createFromBuffer(Buffer.from(clip.png, 'base64'));
      if (image.isEmpty()) return;
      clipboard.writeImage(image);
      this.lastText = '';
      this.lastImage = this.imageSignature();
    }
  }

  private poll() {
    const text = clipboard.readText();
    if (text) {
      if (text !== this.lastText) {
        this.lastText = text;
        if (text.length < 4 * 1024 * 1024) this.send({ text });
      }
      return;
    }
    this.lastText = '';
    const signature = this.imageSignature();
    if (!signature || signature === this.lastImage) return;
    this.lastImage = signature;
    const png = clipboard.readImage().toPNG();
    if (png.length && png.length <= MAX_IMAGE_BYTES) this.send({ png: png.toString('base64') });
  }

  /** A cheap fingerprint of the clipboard image (empty when there is none). */
  private imageSignature(): string {
    if (!clipboard.availableFormats().some((format) => format.startsWith('image/'))) return '';
    const image = clipboard.readImage();
    if (image.isEmpty()) return '';
    const size = image.getSize();
    const thumb = image.resize({ width: 24, quality: 'good' }).toBitmap();
    return `${size.width}x${size.height}:${crypto.createHash('sha1').update(thumb).digest('hex')}`;
  }
}

import { Problem } from './errors.ts';

/** Frame protocol shared with android/native/pty_broker.c (see docs/pty.md). */
export const MAX_FRAME = 16384;

export function inputFrame(bytes: Uint8Array): Buffer {
  if (bytes.length < 1 || bytes.length > MAX_FRAME) throw new Problem('Invalid terminal input size');
  const frame = Buffer.alloc(5 + bytes.length);
  frame[0] = 0x49; // I
  frame.writeUInt32BE(bytes.length, 1);
  Buffer.from(bytes).copy(frame, 5);
  return frame;
}

export function resizeFrame(rows: number, cols: number): Buffer {
  if (!Number.isInteger(rows) || !Number.isInteger(cols) || rows < 1 || cols < 1 || rows > 65535 || cols > 65535) {
    throw new Problem('Invalid terminal size');
  }
  const frame = Buffer.alloc(9);
  frame[0] = 0x52; // R
  frame.writeUInt32BE(4, 1);
  frame.writeUInt16BE(rows, 5);
  frame.writeUInt16BE(cols, 7);
  return frame;
}

export const stopFrame = Buffer.from([0x51, 0, 0, 0, 0]); // Q

export type PtyEvent = { type: 'output'; bytes: Buffer } | { type: 'exit'; status: number } | { type: 'error'; message: string };

export function frameReader(): { push: (chunk: Buffer) => PtyEvent[] } {
  let buffer = Buffer.alloc(0);
  return {
    push(chunk) {
      buffer = buffer.length ? Buffer.concat([buffer, chunk]) : chunk;
      const events: PtyEvent[] = [];
      while (buffer.length >= 5) {
        const length = buffer.readUInt32BE(1);
        if (length > MAX_FRAME) throw new Problem('PTY frame too large');
        if (buffer.length < 5 + length) break;
        const kind = buffer[0];
        const body = buffer.subarray(5, 5 + length);
        if (kind === 0x4f && length > 0) events.push({ type: 'output', bytes: Buffer.from(body) });
        else if (kind === 0x45 && length > 0) events.push({ type: 'error', message: body.toString('utf8') });
        else if (kind === 0x58 && length === 4) events.push({ type: 'exit', status: body.readUInt32BE(0) });
        else throw new Problem('Unknown PTY frame');
        buffer = buffer.subarray(5 + length);
      }
      return events;
    },
  };
}

import { appendFileSync, existsSync, mkdirSync, renameSync, statSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Problem } from './errors.ts';

const MAX_BYTES = 8 * 1024 * 1024;
const KEEP = 1;

/**
 * Append-only JSONL mirror of the SQLite event log. SQLite stays the index and
 * the source of truth for cursors; the journal survives database corruption and
 * can be read without opening the app.
 */
export function openJournal(dir: string) {
  const logs = join(dir, 'logs');
  mkdirSync(logs, { recursive: true, mode: 0o700 });
  const file = (taskId: string, suffix = '') => join(logs, `${taskId}.jsonl${suffix}`);

  return {
    append(taskId: string, event: { seq: number; ts: string; type: string; data: unknown }) {
      if (!/^[a-z0-9][a-z0-9-]{0,47}$/.test(taskId)) throw new Problem('Invalid task id');
      const path = file(taskId);
      try {
        if (existsSync(path) && statSync(path).size > MAX_BYTES) {
          for (let index = KEEP - 1; index > 0; index -= 1) {
            if (existsSync(file(taskId, `.${index}`))) renameSync(file(taskId, `.${index}`), file(taskId, `.${index + 1}`));
          }
          renameSync(path, file(taskId, '.1'));
        }
      } catch { /* rotation is best effort; a full log must not fail a request */ }
      const line = `${JSON.stringify({ seq: event.seq, ts: event.ts, type: event.type, data: event.data })}\n`;
      if (Buffer.byteLength(line) > 64 * 1024) throw new Problem('Event too large for the journal');
      appendFileSync(path, line, { mode: 0o600 });
    },
    read(taskId: string, after = 0, limit = 100) {
      const paths = [file(taskId, '.1'), file(taskId)].filter(existsSync);
      const out: { seq: number; ts: string; type: string; data: unknown }[] = [];
      for (const path of paths) {
        for (const line of readFileSync(path, 'utf8').split('\n')) {
          if (!line) continue;
          let parsed: { seq?: unknown; ts?: unknown; type?: unknown; data?: unknown };
          try { parsed = JSON.parse(line); } catch { continue; /* torn tail line */ }
          if (typeof parsed.seq !== 'number' || typeof parsed.type !== 'string') continue;
          if (parsed.seq <= after) continue;
          out.push({ seq: parsed.seq, ts: String(parsed.ts ?? ''), type: parsed.type, data: parsed.data ?? null });
        }
      }
      return out.sort((a, b) => a.seq - b.seq).slice(0, limit);
    },
  };
}

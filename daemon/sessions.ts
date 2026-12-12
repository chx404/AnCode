import { randomUUID } from 'node:crypto';
import { Problem } from './errors.ts';
import type { PermissionMode } from './agents.ts';

export type SessionState = 'queued' | 'starting' | 'running' | 'interrupted' | 'exited' | 'failed' | 'cancelled';

export type SessionRecord = {
  id: string;
  taskId: string;
  adapter: string;
  mode: PermissionMode;
  state: SessionState;
  createdAt: string;
  startedAt: string | null;
  endedAt: string | null;
  exitCode: number | null;
};

export type SessionStore = {
  insertSession(record: SessionRecord): void;
  updateSession(id: string, patch: Partial<SessionRecord>): void;
  getSession(id: string): SessionRecord | undefined;
  listSessions(taskId: string): SessionRecord[];
  listPending(): SessionRecord[];
};

const ACTIVE: SessionState[] = ['starting', 'running'];

/** Scheduling only: the app owns the PTY, the daemon owns admission and bookkeeping. */
export class SessionEngine {
  private readonly store: SessionStore;
  private readonly maxAgents: number;

  constructor(store: SessionStore, maxAgents = 2) {
    if (!Number.isInteger(maxAgents) || maxAgents < 1 || maxAgents > 8) throw new Error('invalid agent limit');
    this.store = store;
    this.maxAgents = maxAgents;
  }

  private active(): SessionRecord[] {
    return this.store.listPending().filter(s => ACTIVE.includes(s.state));
  }

  activeFor(taskId: string): SessionRecord | undefined {
    return this.active().find(s => s.taskId === taskId);
  }

  /** One session per task, counting queued work so two prompts cannot stack up. */
  pendingFor(taskId: string): SessionRecord | undefined {
    return this.store.listSessions(taskId).find(s => ['queued', 'starting', 'running'].includes(s.state));
  }

  enqueue(taskId: string, adapter: string, mode: PermissionMode): SessionRecord {
    if (this.pendingFor(taskId)) throw new Problem('A session is already pending or active for this task', 409);
    const now = new Date().toISOString();
    const record: SessionRecord = {
      id: randomUUID(), taskId, adapter, mode, state: 'queued', createdAt: now, startedAt: null, endedAt: null, exitCode: null,
    };
    this.store.insertSession(record);
    return record;
  }

  /** The app calls this right before spawning the PTY; a refusal means "stay queued". */
  admit(id: string): SessionRecord {
    const session = this.require(id);
    if (session.state !== 'queued') throw new Problem('Session is not queued', 409);
    if (this.active().length >= this.maxAgents) throw new Problem('No free agent slot', 429);
    this.store.updateSession(id, { state: 'starting', startedAt: new Date().toISOString() });
    return this.require(id);
  }

  start(id: string): SessionRecord {
    const session = this.require(id);
    if (session.state !== 'starting') throw new Problem('Session was not admitted', 409);
    this.store.updateSession(id, { state: 'running' });
    return this.require(id);
  }

  finish(id: string, exitCode: number | null): SessionRecord {
    const session = this.require(id);
    if (!ACTIVE.includes(session.state)) throw new Problem('Session is not active', 409);
    this.store.updateSession(id, {
      state: exitCode === 0 ? 'exited' : 'failed',
      endedAt: new Date().toISOString(),
      exitCode: typeof exitCode === 'number' && Number.isInteger(exitCode) ? exitCode : null,
    });
    return this.require(id);
  }

  interrupt(id: string): SessionRecord {
    const session = this.require(id);
    if (!ACTIVE.includes(session.state)) throw new Problem('Session is not active', 409);
    this.store.updateSession(id, { state: 'interrupted', endedAt: new Date().toISOString() });
    return this.require(id);
  }

  cancel(id: string): SessionRecord {
    const session = this.require(id);
    if (session.state !== 'queued') throw new Problem('Only queued sessions can be cancelled', 409);
    this.store.updateSession(id, { state: 'cancelled', endedAt: new Date().toISOString(), exitCode: null });
    return this.require(id);
  }

  queued(taskId: string): SessionRecord[] {
    return this.store.listSessions(taskId).filter(s => s.state === 'queued');
  }

  slots(): { active: number; max: number } {
    return { active: this.active().length, max: this.maxAgents };
  }

  private require(id: string): SessionRecord {
    const session = this.store.getSession(id);
    if (!session) throw new Problem('Session not found', 404);
    return session;
  }
}

const COMMENT_LIMIT = 8;
const COMMENT_CHARS = 4000;
const PROMPT_BYTES = 16 * 1024;

/** Builds the follow-up prompt from line comments. Never shell-interpreted. */
export function reviewPrompt(
  taskId: string,
  revision: string,
  comments: { file: string; hunk: string; line: number; text: string }[],
): string {
  if (!comments.length) throw new Problem('No review comments to send');
  if (comments.length > COMMENT_LIMIT) throw new Problem(`Send at most ${COMMENT_LIMIT} comments at once`);
  const clean = (value: string, max: number) => {
    if (typeof value !== 'string') throw new Problem('Invalid review comment');
    const text = value.replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/g, '').trim();
    if (!text || text.length > max) throw new Problem('Invalid review comment');
    return text;
  };
  const body = comments.map((comment, index) => {
    const file = clean(comment.file, 512);
    const hunk = clean(comment.hunk, 256);
    if (!Number.isSafeInteger(comment.line) || comment.line < 0) throw new Problem('Invalid review line');
    return `${index + 1}. ${file} line ${comment.line}\n   hunk ${hunk}\n   ${clean(comment.text, COMMENT_CHARS).replace(/\n/g, '\n   ')}`;
  }).join('\n');
  const prompt = `Review comments for ${taskId} (diff ${revision}). Apply them in this worktree, keep the change focused, and explain what you changed:\n\n${body}\n`;
  if (Buffer.byteLength(prompt) > PROMPT_BYTES) throw new Problem('Review prompt is too large');
  return prompt;
}

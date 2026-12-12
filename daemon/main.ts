import { randomBytes, timingSafeEqual, createHash } from 'node:crypto';
import { createServer } from 'node:http';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { mkdir } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { addTask, diffTask, mergeTask, Problem, removeTask } from './workspace.ts';
import { openStore } from './store.ts';
import { BUILTIN_ADAPTERS, agentArgv, isPermissionMode, permissionArgs, resolveAdapter } from './agents.ts';
import { SessionEngine, reviewPrompt } from './sessions.ts';
import { openJournal } from './journal.ts';

process.umask(0o077);
const root = resolve(process.env.ORCA_HOME ?? '.orca-data');
await mkdir(root, { recursive: true, mode: 0o700 });
const store = openStore(root);
const sessions = new SessionEngine(store, Number(process.env.ORCA_MAX_AGENTS ?? 2));
const journal = openJournal(root);
// Every event is indexed in SQLite and mirrored to the task's JSONL journal.
const recordEvent = (taskId: string, type: string, data: unknown) => {
  const event = store.event(taskId, type, data);
  journal.append(taskId, event);
  return event;
};
const token = randomBytes(32).toString('hex');
const auth = Buffer.from(`Bearer ${token}`);
const hash = (x: unknown) => createHash('sha256').update(JSON.stringify(x)).digest('hex');
let port = 0;
// Serialize admitted Git operations. Different task agents run independently in the future PTY broker.
let pending = Promise.resolve<unknown>(undefined), depth = 0;
function serial<T>(fn: () => Promise<T>) {
  if (depth >= 32) throw new Problem('Request queue full', 503);
  depth++;
  const result = pending.then(fn).finally(() => { depth--; });
  pending = result.catch(() => undefined);
  return result;
}

async function jsonBody(req: IncomingMessage) {
  if (req.headers['content-type']?.split(';')[0] !== 'application/json') throw new Problem('Expected application/json', 415);
  const chunks: Buffer[] = [];
  let bytes = 0, limited = false;
  for await (const chunk of req) {
    bytes += chunk.length;
    if (bytes > 64 * 1024) { limited = true; continue; }
    chunks.push(chunk);
  }
  if (limited) throw new Problem('Request body too large', 413);
  try {
    const value = JSON.parse(Buffer.concat(chunks).toString());
    if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error();
    return value;
  } catch { throw new Problem('Expected a JSON object'); }
}

const send = (res: ServerResponse, status: number, data: unknown) => {
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' });
  res.end(JSON.stringify(data));
};

async function route(req: IncomingMessage, res: ServerResponse) {
  const candidate = Buffer.from(req.headers.authorization ?? '');
  if (req.headers.host !== `127.0.0.1:${port}` || candidate.length !== auth.length || !timingSafeEqual(candidate, auth)) throw new Problem('Authentication required', 401);
  if (req.headers.origin !== undefined) throw new Problem('Browser-origin requests are disabled', 403);
  if (!req.url?.startsWith('/')) throw new Problem('Invalid request target');
  const url = new URL(`http://127.0.0.1:${port}${req.url}`);
  const verb = req.method;
  if (url.pathname === '/v1/health' && verb === 'GET') return send(res, 200, { version: 1 });
  if (url.pathname === '/v1/adapters' && verb === 'GET') {
    return send(res, 200, {
      adapters: BUILTIN_ADAPTERS.map(({ id, label, binary, modes, env, terminalOnly, verifiedAgainst }) =>
        ({ id, label, binary, modes: Object.keys(modes), env, terminalOnly, verifiedAgainst })),
      slots: sessions.slots(),
    });
  }
  const sessionRoute = /^\/v1\/sessions\/([0-9a-f-]{36})(?:\/(admit|started|finished|interrupt))?$/.exec(url.pathname);
  if (sessionRoute) {
    const [, sessionId, step] = sessionRoute;
    if (verb === 'DELETE' && !step) return send(res, 200, sessions.cancel(sessionId));
    if (verb === 'POST' && step === 'admit') return send(res, 200, sessions.admit(sessionId));
    if (verb === 'POST' && step === 'started') return send(res, 200, sessions.start(sessionId));
    if (verb === 'POST' && step === 'interrupt') return send(res, 200, sessions.interrupt(sessionId));
    if (verb === 'POST' && step === 'finished') {
      const { exitCode } = await jsonBody(req);
      if (exitCode !== null && !Number.isSafeInteger(exitCode)) throw new Problem('Expected an integer exitCode or null');
      const record = sessions.finish(sessionId, exitCode);
      recordEvent(record.taskId, 'session.finished', { session: record.id, state: record.state, exitCode: record.exitCode });
      return send(res, 200, record);
    }
    throw new Problem('Route not found', 404);
  }
  if (url.pathname === '/v1/tasks') {
    if (verb === 'GET') return send(res, 200, store.list());
    if (verb === 'POST') {
      const { id, repo, base, allowDirty } = await jsonBody(req);
      if ([id, repo, base].some(x => typeof x !== 'string') || (allowDirty !== undefined && typeof allowDirty !== 'boolean')) throw new Problem('Expected id, repo, base and optional allowDirty');
      const task = await serial(async () => {
        if (store.get(id)) throw new Problem('Task already exists', 409);
        const task = await addTask(join(root, 'worktrees'), id, repo, base, allowDirty === true);
        store.insert(task);
        return task;
      });
      return send(res, 201, task);
    }
  }
  const match = /^\/v1\/tasks\/([a-z0-9][a-z0-9-]{0,47})(?:\/(diff|merge|review|events|sessions|review-prompt))?$/.exec(url.pathname);
  if (!match) throw new Problem('Route not found', 404);
  const [, id, action] = match;
  const task = () => {
    const cur = store.get(id);
    if (!cur) throw new Problem('Task not found', 404);
    return cur;
  };
  if (verb === 'DELETE' && !action) {
    await serial(async () => { await removeTask(task()); store.remove(id); });
    return send(res, 200, { removed: true });
  }
  if (verb === 'POST' && action === 'merge') return send(res, 200, { output: await serial(() => mergeTask(task())) });
  if (verb === 'GET' && action === 'diff') {
    const diff = await serial(() => diffTask(task()));
    return send(res, 200, { ...diff, revision: hash(diff) });
  }
  if (verb === 'POST' && action === 'review') {
    const { revision, file, hunk, line, text } = await jsonBody(req);
    if (typeof revision !== 'string' || ![file, hunk, line].every(x => Number.isSafeInteger(x) && x >= 0) || typeof text !== 'string' || !text.trim() || text.length > 4000) throw new Problem('Expected revision, file, hunk, line and comment text');
    const event = await serial(async () => {
      const diff = await diffTask(task());
      if (revision !== hash(diff)) throw new Problem('Diff changed; refresh before reviewing', 409);
      const f = diff.files[file], h = f?.hunks[hunk], anchor = h?.lines[line];
      if (!anchor || anchor.kind === 'note') throw new Problem('Review line not found', 404);
      return recordEvent(id, 'review.comment', { revision, file: f.header, hunk: h.header, anchor, text });
    });
    return send(res, 201, event);
  }
  if (verb === 'POST' && action === 'sessions') {
    const existing = task();
    const { adapter, mode } = await jsonBody(req);
    const resolved = resolveAdapter(adapter);
    if (!isPermissionMode(mode)) throw new Problem('Unsupported permission mode');
    permissionArgs(resolved, mode);
    const record = sessions.enqueue(existing.id, resolved.id, mode);
    recordEvent(existing.id, 'session.queued', { session: record.id, adapter: resolved.id, mode });
    return send(res, 201, { session: record, argv: agentArgv(resolved, mode), slots: sessions.slots() });
  }
  if (verb === 'GET' && action === 'sessions') {
    task();
    return send(res, 200, { sessions: store.listSessions(id), slots: sessions.slots() });
  }
  if (verb === 'POST' && action === 'review-prompt') {
    const existing = task();
    const { seqs } = await jsonBody(req);
    if (!Array.isArray(seqs) || seqs.length < 1 || seqs.length > 8 || !seqs.every(Number.isSafeInteger)) throw new Problem('Expected 1–8 review comment ids');
    const comments = seqs.map(seq => {
      const event = store.eventAt(existing.id, Number(seq));
      if (!event || event.type !== 'review.comment') throw new Problem('Unknown review comment', 404);
      return event.data as { revision: string; file: string; hunk: string; anchor: { new: number | null; old: number | null }; text: string };
    });
    const revision = comments[0].revision;
    if (comments.some(comment => comment.revision !== revision)) throw new Problem('Comments span different diff revisions', 409);
    const prompt = reviewPrompt(existing.id, revision, comments.map(comment => ({
      file: comment.file, hunk: comment.hunk, line: comment.anchor.new ?? comment.anchor.old ?? 0, text: comment.text,
    })));
    recordEvent(existing.id, 'review.sent', { revision, seqs });
    return send(res, 200, { prompt });
  }
  if (verb === 'GET' && action === 'events') {
    task();
    const after = Number(url.searchParams.get('after') ?? '0');
    if (!Number.isSafeInteger(after) || after < 0) throw new Problem('Invalid event cursor');
    const source = url.searchParams.get('source') === 'journal' ? journal.read(id, after, 100) : store.events(id, after);
    return send(res, 200, source);
  }
  throw new Problem('Route not found', 404);
}

const server = createServer({ requestTimeout: 15000, headersTimeout: 5000 }, (req, res) => {
  route(req, res).catch(error => {
    if (res.destroyed || res.headersSent) return;
    if (error instanceof Problem) send(res, error.status, { error: error.message });
    else { process.stderr.write(`Orca request failed: ${error?.code ?? 'internal'}\n`); send(res, 500, { error: 'Internal error' }); }
  });
});
server.maxConnections = 64;
server.listen(0, '127.0.0.1', () => {
  const address = server.address();
  if (!address || typeof address === 'string') throw new Error('Invalid listener address');
  port = address.port;
  // Bootstrap pipe only. Android launcher must consume this record without writing it to logs.
  process.stdout.write(JSON.stringify({ version: 1, port, token }) + '\n');
});
for (const signal of ['SIGINT', 'SIGTERM']) process.once(signal, () => server.close(async () => { await pending; store.close(); }));

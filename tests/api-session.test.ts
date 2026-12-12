import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { mkdtemp, mkdir, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { git } from '../daemon/workspace.ts';

test('session, adapter and review-prompt API', { timeout: 20_000 }, async () => {
  const root = await mkdtemp(join(tmpdir(), 'orca-api-'));
  const repo = join(root, 'repo');
  await mkdir(repo);
  await git(repo, 'init', '-b', 'main');
  await git(repo, 'config', 'user.email', 'orca@example.invalid');
  await git(repo, 'config', 'user.name', 'Orca Test');
  await writeFile(join(repo, 'a.txt'), 'one\n');
  await git(repo, 'add', '.');
  await git(repo, 'commit', '-qm', 'init');
  const daemon = spawn(process.execPath, ['daemon/main.ts'], {
    stdio: ['ignore', 'pipe', 'inherit'],
    env: { ...process.env, ORCA_HOME: join(root, 'data'), ORCA_MAX_AGENTS: '1' },
  });
  const exited = once(daemon, 'exit');
  const pipe = createInterface({ input: daemon.stdout });
  try {
    const line = await once(pipe, 'line').then(a => a[0]);
    const { token, port } = JSON.parse(line);
    const call = async (path: string, method = 'GET', body?: object) => {
      const response = await fetch(`http://127.0.0.1:${port}/v1${path}`, {
        method, headers: { Authorization: `Bearer ${token}`, ...(body ? { 'Content-Type': 'application/json' } : {}) },
        body: body && JSON.stringify(body),
      });
      return { status: response.status, body: await response.json() };
    };
    const create = async (id: string) => (await call('/tasks', 'POST', { id, repo, base: 'main' })).body;
    await create('task-a');
    await create('task-b');
    await create('task-c');

    const catalog = await call('/adapters');
    assert.equal(catalog.status, 200);
    assert.deepEqual(catalog.body.adapters.map((a: { id: string }) => a.id), ['claude', 'codex', 'gemini', 'opencode']);
    assert.deepEqual(catalog.body.slots, { active: 0, max: 1 });
    assert.ok(catalog.body.adapters.every((a: { verifiedAgainst: string | null }) => a.verifiedAgainst === null));

    assert.equal((await call('/tasks/task-a/sessions', 'POST', { adapter: 'codex', mode: 'yolo' })).status, 400);
    assert.equal((await call('/tasks/task-a/sessions', 'POST', { adapter: 'shell', mode: 'manual' })).status, 400);
    const started = await call('/tasks/task-a/sessions', 'POST', { adapter: 'claude', mode: 'auto-edit' });
    assert.equal(started.status, 201);
    assert.deepEqual(started.body.argv, ['claude', '--permission-mode', 'acceptEdits']);
    assert.equal((await call('/tasks/task-a/sessions', 'POST', { adapter: 'claude', mode: 'manual' })).status, 409);

    const a = started.body.session.id;
    assert.equal((await call(`/sessions/${a}/started`, 'POST')).status, 409);
    assert.equal((await call(`/sessions/${a}/admit`, 'POST')).body.state, 'starting');
    assert.equal((await call(`/sessions/${a}/started`, 'POST')).body.state, 'running');

    const queued = await call('/tasks/task-b/sessions', 'POST', { adapter: 'gemini', mode: 'manual' });
    assert.equal(queued.body.session.state, 'queued');
    const b = queued.body.session.id;
    assert.equal((await call(`/sessions/${b}/admit`, 'POST')).status, 429);
    assert.equal((await call(`/sessions/${a}/finished`, 'POST', { exitCode: 0 })).body.state, 'exited');
    assert.equal((await call(`/sessions/${b}/admit`, 'POST')).body.state, 'starting');
    assert.equal((await call(`/sessions/${b}/interrupt`, 'POST')).body.state, 'interrupted');
    assert.equal((await call(`/sessions/${b}/finished`, 'POST', { exitCode: null })).status, 409);
    const c = (await call('/tasks/task-c/sessions', 'POST', { adapter: 'opencode', mode: 'manual' })).body.session.id;
    assert.equal((await call(`/sessions/${c}`, 'DELETE')).body.state, 'cancelled');

    const worktree = startupWorktree(root, 'task-a');
    await writeFile(join(worktree, 'a.txt'), 'two\n');
    const diff = await call('/tasks/task-a/diff');
    const review = await call('/tasks/task-a/review', 'POST', {
      revision: diff.body.revision, file: 0, hunk: 0, line: 1, text: 'Keep the original wording',
    });
    assert.equal(review.status, 201);
    const prompt = await call('/tasks/task-a/review-prompt', 'POST', { seqs: [review.body.seq] });
    assert.equal(prompt.status, 200);
    assert.match(prompt.body.prompt, /Review comments for task-a/);
    assert.match(prompt.body.prompt, /a\.txt line 1/);
    assert.match(prompt.body.prompt, /Keep the original wording/);
    assert.equal((await call('/tasks/task-b/review-prompt', 'POST', { seqs: [review.body.seq] })).status, 404);
    assert.equal((await call('/tasks/task-a/review-prompt', 'POST', { seqs: [] })).status, 400);
    const events = await call('/tasks/task-a/events');
    assert.deepEqual(events.body.map((event: { type: string }) => event.type),
      ['session.queued', 'session.finished', 'review.comment', 'review.sent']);
    const journal = await call('/tasks/task-a/events?source=journal');
    assert.equal(journal.status, 200);
    assert.deepEqual(journal.body.map((event: { type: string }) => event.type),
      ['session.queued', 'session.finished', 'review.comment', 'review.sent']);
    assert.deepEqual(journal.body, events.body);
    assert.equal((await call(`/sessions/${a}/finished`, 'POST', { exitCode: 0 })).status, 409);
    assert.equal((await call('/sessions/00000000-0000-0000-0000-000000000000/interrupt', 'POST')).status, 404);
  } finally {
    daemon.kill('SIGTERM');
    await exited;
    pipe.close();
    await rm(root, { recursive: true, force: true });
  }
});

function startupWorktree(root: string, task: string): string {
  return join(root, 'data', 'worktrees', task);
}

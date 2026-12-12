import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { mkdtemp, mkdir, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { git, parseDiff } from '../daemon/workspace.ts';

test('parse binary metadata, zero-length ranges, and no-newline markers', () => {
  const files = parseDiff('diff --git a/bin b/bin\nBinary files a/bin and b/bin differ\ndiff --git a/a b/a\n@@ -0,0 +1,2 @@\n+x\n+y\n\\ No newline at end of file\n');
  assert.equal(files.length, 2);
  assert.deepEqual(files[0].hunks, []);
  assert.deepEqual(files[1].hunks[0].lines.map(x => [x.kind, x.old, x.new]), [['add', null, 1], ['add', null, 2], ['note', null, null]]);
});

test('launch daemon and exercise two isolated Git worktrees', { timeout: 15_000 }, async () => {
  const root = await mkdtemp(join(tmpdir(), 'orca-test-'));
  const repo = join(root, 'repo');
  await mkdir(repo);
  await git(repo, 'init', '-b', 'main');
  await git(repo, 'config', 'user.email', 'orca@example.invalid');
  await git(repo, 'config', 'user.name', 'Orca Test');
  await writeFile(join(repo, 'a.txt'), 'before\n');
  await git(repo, 'add', '.');
  await git(repo, 'commit', '-qm', 'init');
  const daemon = spawn(process.execPath, ['daemon/main.ts'], { stdio: ['ignore', 'pipe', 'inherit'], env: { ...process.env, ORCA_HOME: join(root, 'data') } });
  const exited = once(daemon, 'exit');
  const pipe = createInterface({ input: daemon.stdout });
  try {
    const line = await Promise.race([once(pipe, 'line').then(a => a[0]), exited.then(() => { throw Error('daemon exited before readiness'); })]);
    const { token, port } = JSON.parse(line);
    // The Android launcher parses exactly this bootstrap record, so pin its shape.
    assert.deepEqual(Object.keys(JSON.parse(line)).sort(), ['port', 'token', 'version']);
    assert.equal(JSON.parse(line).version, 1);
    assert.match(token, /^[0-9a-f]{64}$/);
    assert.ok(Number.isInteger(port) && port > 1024 && port < 65536);
    assert.ok(Buffer.byteLength(line) < 512);
    const url = `http://127.0.0.1:${port}`;
    const req = (path: string, method = 'GET', body?: object) => fetch(`${url}/v1${path}`, { method, headers: { Authorization: `Bearer ${token}`, ...(body ? { 'Content-Type': 'application/json' } : {}) }, body: body && JSON.stringify(body) });
    assert.equal((await fetch(`${url}/v1/health`)).status, 401);
    assert.equal((await fetch(`${url}/v1/health`, { headers: { Authorization: `Bearer ${token}`, Origin: 'https://example.invalid' } })).status, 403);
    const config = { repo, base: 'main' };
    assert.equal((await req('/tasks', 'POST', { ...config, id: '中文' })).status, 400);
    await writeFile(join(repo, 'dirty'), 'local only');
    assert.equal((await req('/tasks', 'POST', { ...config, id: 'first' })).status, 409);
    const pair = await Promise.all([req('/tasks', 'POST', { ...config, id: 'first', allowDirty: true }), req('/tasks', 'POST', { ...config, id: 'second', allowDirty: true })]);
    assert.deepEqual(pair.map(r => r.status), [201, 201]);
    const [a, b] = await Promise.all(pair.map(r => r.json()));
    assert.equal(a.baseOid, b.baseOid);
    assert.equal((await req('/tasks/first/diff').then(r => r.json())).untracked.length, 0);
    await rm(join(repo, 'dirty'));
    await writeFile(join(a.path, 'a.txt'), 'after\n');
    const diff = await req('/tasks/first/diff').then(r => r.json());
    assert.equal(diff.files[0].hunks[0].lines[1].new, 1);
    assert.deepEqual((await req('/tasks/second/diff').then(r => r.json())).files, []);
    const review = { revision: diff.revision, file: 0, hunk: 0, line: 1, text: 'Explain this change' };
    assert.equal((await req('/tasks/first/review', 'POST', review)).status, 201);
    assert.equal((await req('/tasks/first/events').then(r => r.json()))[0].data.text, review.text);
    await writeFile(join(a.path, 'a.txt'), 'revised\n');
    assert.equal((await req('/tasks/first/review', 'POST', review)).status, 409);
    assert.equal((await req('/tasks/first', 'DELETE')).status, 409);
    await git(a.path, 'commit', '-qam', 'change');
    assert.equal((await req('/tasks/first', 'DELETE')).status, 409);
    assert.equal((await req('/tasks/first/merge', 'POST')).status, 200);
    assert.equal((await git(repo, 'show', 'HEAD:a.txt')).trim(), 'revised');
    assert.equal((await req('/tasks/first', 'DELETE')).status, 200);
    assert.equal((await req('/tasks/first/events')).status, 404);
  } finally {
    daemon.kill('SIGTERM');
    await exited;
    pipe.close();
    await rm(root, { recursive: true, force: true });
  }
});

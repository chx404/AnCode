import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, appendFile, readFile, rm, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { openJournal } from '../daemon/journal.ts';

test('journal mirrors events and tolerates a torn tail', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'orca-journal-'));
  try {
    const journal = openJournal(dir);
    journal.append('task-a', { seq: 1, ts: 't1', type: 'review.comment', data: { text: 'one' } });
    journal.append('task-a', { seq: 2, ts: 't2', type: 'session.queued', data: { adapter: 'claude' } });
    journal.append('task-b', { seq: 1, ts: 't3', type: 'other', data: null });
    const raw = await readFile(join(dir, 'logs', 'task-a.jsonl'), 'utf8');
    assert.equal(raw.split('\n').filter(Boolean).length, 2);
    assert.deepEqual(journal.read('task-a').map(event => event.seq), [1, 2]);
    assert.deepEqual(journal.read('task-a', 1).map(event => event.seq), [2]);
    assert.deepEqual(journal.read('task-b').map(event => event.type), ['other']);
    assert.deepEqual(journal.read('missing'), []);

    await appendFile(join(dir, 'logs', 'task-a.jsonl'), '{"seq":3,"ty');
    assert.deepEqual(journal.read('task-a').map(event => event.seq), [1, 2]);
    assert.throws(() => journal.append('../escape', { seq: 1, ts: '', type: 'x', data: null }), /Invalid task id/);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test('journal rotates once the file is large', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'orca-journal-rot-'));
  try {
    const journal = openJournal(dir);
    const padding = 'x'.repeat(60_000);
    for (let seq = 1; seq <= 150; seq += 1) journal.append('task-rot', { seq, ts: 't', type: 'note', data: padding });
    const main = await stat(join(dir, 'logs', 'task-rot.jsonl'));
    assert.ok(main.size <= 8 * 1024 * 1024 + 70_000, `unrotated size ${main.size}`);
    const rotated = await stat(join(dir, 'logs', 'task-rot.jsonl.1'));
    assert.ok(rotated.size > 0);
    const first = journal.read('task-rot', 0, 5);
    assert.equal(first.length, 5);
    assert.ok(first[0].seq < 150);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

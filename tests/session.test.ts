import test from 'node:test';
import assert from 'node:assert/strict';
import { BUILTIN_ADAPTERS, agentArgv, agentEnv, permissionArgs, resolveAdapter, validateAdapter } from '../daemon/agents.ts';
import { SessionEngine, reviewPrompt, type SessionRecord } from '../daemon/sessions.ts';

function memoryStore() {
  const rows = new Map<string, SessionRecord>();
  return {
    rows,
    insertSession(record: SessionRecord) { rows.set(record.id, record); },
    updateSession(id: string, patch: Partial<SessionRecord>) {
      const current = rows.get(id);
      if (current) rows.set(id, { ...current, ...patch, id });
    },
    getSession(id: string) { return rows.get(id); },
    listSessions(taskId: string) { return [...rows.values()].filter(row => row.taskId === taskId); },
    listPending() { return [...rows.values()]; },
  };
}

test('adapter table rejects unknown ids, modes and unsafe arguments', () => {
  assert.throws(() => resolveAdapter('nope'), /Unknown agent adapter/);
  assert.throws(() => resolveAdapter('../../bin/sh'), /Unknown agent adapter/);
  const codex = resolveAdapter('codex');
  assert.deepEqual(permissionArgs(codex, 'auto-edit'), ['--full-auto']);
  assert.throws(() => permissionArgs(codex, 'yolo'), /does not support yolo/);
  assert.throws(() => permissionArgs(codex, 'sudo'), /Unsupported permission mode/);
  const gemini = resolveAdapter('gemini');
  assert.deepEqual(agentArgv(gemini, 'yolo', ['--verbose']), ['gemini', '--approval-mode', 'yolo', '--verbose']);
  const opencode = resolveAdapter('opencode');
  assert.equal(opencode.terminalOnly, true);
  assert.throws(() => agentArgv(opencode, 'auto-edit'), /does not support auto-edit/);
  assert.throws(() => agentArgv(opencode, 'manual', ['--x']), /manual terminal mode/);
  assert.ok(BUILTIN_ADAPTERS.every(adapter => adapter.verifiedAgainst === null));
});

test('adapter environment allowlist never leaks daemon secrets or loader hooks', () => {
  const claude = resolveAdapter('claude');
  const env = agentEnv(claude, {
    ANTHROPIC_API_KEY: 'sk-test', ANTHROPIC_BASE_URL: 'https://example.invalid', HTTPS_PROXY: 'http://proxy.invalid',
    ORCA_TOKEN: 'secret', OPENAI_API_KEY: 'other', LD_PRELOAD: '/tmp/evil.so', PROOT_LOADER: '/tmp/x',
    BASH_ENV: '/tmp/env', ANTHROPIC_API_KEY_EXTRA: 'x',
  });
  assert.deepEqual(env, { ANTHROPIC_API_KEY: 'sk-test', ANTHROPIC_BASE_URL: 'https://example.invalid', HTTPS_PROXY: 'http://proxy.invalid' });
  assert.deepEqual(agentEnv(claude, { ANTHROPIC_API_KEY: 'bad\u0000value' }), {});
});

test('custom adapter validation enforces shape', () => {
  const base = { id: 'mine', label: 'Mine', binary: 'mine-cli', modes: { manual: [] }, env: ['MINE_KEY'] };
  const adapter = validateAdapter(base);
  assert.equal(adapter.terminalOnly, true);
  assert.throws(() => validateAdapter({ ...base, id: 'claude' }), /reserved/);
  assert.throws(() => validateAdapter({ ...base, binary: '../sh' }), /Invalid adapter binary/);
  assert.throws(() => validateAdapter({ ...base, modes: { root: [] } }), /Unsupported permission mode/);
  assert.throws(() => validateAdapter({ ...base, env: ['not-a-name'] }), /environment allowlist/);
  assert.throws(() => validateAdapter({ ...base, modes: { manual: ['a\u0000b'] } }), /Invalid argument/);
});

test('session engine enforces one session per task and a global limit', () => {
  const engine = new SessionEngine(memoryStore(), 2);
  const first = engine.enqueue('task-a', 'claude', 'manual');
  assert.throws(() => engine.enqueue('task-a', 'claude', 'manual'), /already pending or active/);
  const second = engine.enqueue('task-b', 'gemini', 'auto-edit');
  const third = engine.enqueue('task-c', 'codex', 'manual');

  assert.equal(engine.admit(first.id).state, 'starting');
  assert.equal(engine.admit(second.id).state, 'starting');
  assert.throws(() => engine.admit(third.id), /No free agent slot/);
  assert.throws(() => engine.start(third.id), /was not admitted/);

  assert.equal(engine.start(first.id).state, 'running');
  assert.throws(() => engine.admit(first.id), /not queued/);
  assert.equal(engine.finish(first.id, 0).state, 'exited');
  assert.equal(engine.admit(third.id).state, 'starting');
  assert.deepEqual(engine.slots(), { active: 2, max: 2 });

  assert.equal(engine.interrupt(second.id).state, 'interrupted');
  assert.throws(() => engine.interrupt(second.id), /not active/);
  assert.throws(() => engine.finish(second.id, 1), /not active/);
  assert.equal(engine.cancel(engine.enqueue('task-d', 'claude', 'manual').id).state, 'cancelled');
  assert.throws(() => engine.cancel(third.id), /Only queued sessions/);
});

test('review prompt is bounded and strips control characters', () => {
  const prompt = reviewPrompt('fix-login', 'a'.repeat(64), [
    { file: 'src/a.ts', hunk: '@@ -1,2 +1,2 @@', line: 12, text: 'Use a constant\u0007 here' },
    { file: 'src/b.ts', hunk: '@@ -3 +3 @@', line: 3, text: 'And here' },
  ]);
  assert.match(prompt, /^Review comments for fix-login \(diff a{64}\)/);
  assert.match(prompt, /1\. src\/a\.ts line 12\n   hunk @@ -1,2 \+1,2 @@\n   Use a constant here\n2\. src\/b\.ts line 3/);
  assert.ok(!prompt.includes('\u0007'));
  assert.throws(() => reviewPrompt('t', 'r', []), /No review comments/);
  assert.throws(() => reviewPrompt('t', 'r', Array.from({ length: 9 }, () => ({ file: 'a', hunk: '@@', line: 1, text: 'x' }))), /at most 8/);
  assert.throws(() => reviewPrompt('t', 'r', [{ file: 'a', hunk: '@@', line: 1, text: 'x'.repeat(9000) }]), /Invalid review comment/);
  assert.throws(() => reviewPrompt('t', 'r', [{ file: 'a', hunk: '@@', line: 1, text: '   ' }]), /Invalid review comment/);
});

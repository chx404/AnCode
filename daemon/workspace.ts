import { spawn } from 'node:child_process';
import { mkdir, realpath } from 'node:fs/promises';
import { isAbsolute, join, resolve } from 'node:path';

export { Problem } from './errors.ts';
import { Problem } from './errors.ts';

export function git(cwd: string, ...args: string[]): Promise<string> {
  return new Promise((done, fail) => {
    const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith('GIT_')));
    const child = spawn('git', ['-c', 'core.hooksPath=/dev/null', '-C', cwd, ...args], {
      env: { ...env, GIT_TERMINAL_PROMPT: '0', LC_ALL: 'C.UTF-8' }, stdio: ['ignore', 'pipe', 'pipe'],
    });
    const out: Buffer[] = [], err: Buffer[] = [];
    let size = 0, limited = false;
    const timer = setTimeout(() => child.kill('SIGKILL'), 30_000);
    for (const [stream, sink] of [[child.stdout, out], [child.stderr, err]] as const) {
      stream.on('data', (chunk: Buffer) => {
        size += chunk.length;
        if (size <= 8 * 1024 * 1024) sink.push(chunk);
        else { limited = true; child.kill('SIGKILL'); }
      });
    }
    child.once('error', error => { clearTimeout(timer); fail(error); });
    child.once('close', code => {
      clearTimeout(timer);
      if (limited) fail(new Problem('Git output exceeds 8 MiB', 413));
      else if (code !== 0) fail(new Problem(code === null ? 'Git operation timed out or was interrupted' : Buffer.concat(err).toString().trim() || `git exited ${code}`, 409));
      else done(Buffer.concat(out).toString());
    });
  });
}

export type Task = { id: string; repo: string; path: string; branch: string; baseBranch: string; baseOid: string };

export async function clean(path: string) {
  return !(await git(path, 'status', '--porcelain=v1', '-z', '--untracked-files=all'));
}

export async function addTask(root: string, id: string, repoPath: string, base: string, allowDirty = false): Promise<Task> {
  if (!/^[a-z0-9][a-z0-9-]{0,47}$/.test(id)) throw new Problem('Task slug must be 1–48 lowercase ASCII letters, digits or hyphens');
  if (!/^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$/.test(base)) throw new Problem('Invalid ASCII base branch');
  if (!isAbsolute(repoPath) || /[\r\n\0]/.test(repoPath)) throw new Problem('Expected an absolute repository path');
  const intended = await realpath(repoPath).catch(() => { throw new Problem('Repository path not found', 404); });
  const top = (await git(intended, 'rev-parse', '--show-toplevel')).replace(/\r?\n$/, '');
  if (await realpath(top) !== intended) throw new Problem('Select the repository root');
  await git(top, 'check-ref-format', `refs/heads/${base}`);
  if (!await clean(top) && !allowDirty) throw new Problem('Repository has uncommitted changes; confirm to branch from the committed base only', 409);
  const baseOid = (await git(top, 'rev-parse', '--verify', `refs/heads/${base}^{commit}`)).trim();
  await mkdir(root, { recursive: true, mode: 0o700 });
  const path = resolve(root, id), branch = `orca/${id}`;
  await git(top, 'worktree', 'add', '-b', branch, '--', path, baseOid);
  return { id, repo: intended, path, branch, baseBranch: base, baseOid };
}

export async function mergeTask(task: Task) {
  if (!await clean(task.path) || !await clean(task.repo)) throw new Problem('Commit worktree changes and clean the base checkout before merging', 409);
  if ((await git(task.repo, 'symbolic-ref', '--quiet', 'HEAD')).trim() !== `refs/heads/${task.baseBranch}`) throw new Problem('Check out the original base branch in the source repository', 409);
  if ((await git(task.path, 'symbolic-ref', '--quiet', 'HEAD')).trim() !== `refs/heads/${task.branch}`) throw new Problem('Task branch is not checked out', 409);
  return git(task.repo, 'merge', '--ff-only', '--', `refs/heads/${task.branch}`);
}

export async function removeTask(task: Task) {
  if (!await clean(task.path)) throw new Problem('Worktree has uncommitted changes', 409);
  const head = (await git(task.path, 'rev-parse', 'HEAD')).trim();
  await git(task.repo, 'merge-base', '--is-ancestor', head, `refs/heads/${task.baseBranch}`);
  await git(task.repo, 'worktree', 'remove', '--', task.path);
  // Keep the branch as a recovery reference. Branch reclamation is explicit.
}

export type DiffLine = { kind: string; old: number | null; new: number | null; text: string };
export type Hunk = { header: string; lines: DiffLine[] };
export type FileDiff = { header: string; metadata: string[]; hunks: Hunk[] };

export function parseDiff(patch: string): FileDiff[] {
  const files: FileDiff[] = [];
  let file: FileDiff | undefined, hunk: Hunk | undefined, a = 0, b = 0;
  for (const line of patch.replace(/\n$/, '').split('\n')) {
    if (line.startsWith('diff --git ')) {
      file = { header: line, metadata: [], hunks: [] }; files.push(file); hunk = undefined;
    } else if (file) {
      const match = /^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/.exec(line);
      if (match) { a = Number(match[1]); b = Number(match[2]); hunk = { header: line, lines: [] }; file.hunks.push(hunk); }
      else if (!hunk) file.metadata.push(line);
      else if (line[0] === '+') hunk.lines.push({ kind: 'add', old: null, new: b++, text: line.slice(1) });
      else if (line[0] === '-') hunk.lines.push({ kind: 'delete', old: a++, new: null, text: line.slice(1) });
      else if (line[0] === ' ') hunk.lines.push({ kind: 'context', old: a++, new: b++, text: line.slice(1) });
      else hunk.lines.push({ kind: 'note', old: null, new: null, text: line });
    }
  }
  return files;
}

export async function diffTask(task: Task) {
  const patch = await git(task.path, 'diff', '--no-ext-diff', '--no-textconv', '--no-color', '--no-renames', task.baseOid, '--');
  const untracked = (await git(task.path, 'ls-files', '--others', '--exclude-standard', '-z')).split('\0').filter(Boolean);
  return { files: parseDiff(patch), untracked };
}

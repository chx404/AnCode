import { Problem } from './errors.ts';

export type PermissionMode = 'manual' | 'auto-edit' | 'yolo';

export type AdapterDef = {
  id: string;
  label: string;
  binary: string;
  modes: Partial<Record<PermissionMode, string[]>>;
  env: string[];
  terminalOnly: boolean;
  /** Set only after the argv below was exercised against a pinned CLI release. */
  verifiedAgainst: string | null;
};

/**
 * Argument templates are unverified until `verifiedAgainst` is set, which is
 * deliberate: CLI flags change between releases. Ship no mode the CLI does not
 * actually support for the pinned version.
 */
export const BUILTIN_ADAPTERS: AdapterDef[] = [
  {
    id: 'claude', label: 'Claude Code', binary: 'claude',
    modes: { manual: [], 'auto-edit': ['--permission-mode', 'acceptEdits'], yolo: ['--dangerously-skip-permissions'] },
    env: ['ANTHROPIC_API_KEY', 'ANTHROPIC_BASE_URL', 'HTTPS_PROXY', 'NO_PROXY'],
    terminalOnly: false, verifiedAgainst: null,
  },
  {
    id: 'codex', label: 'Codex CLI', binary: 'codex',
    modes: { manual: [], 'auto-edit': ['--full-auto'] },
    env: ['OPENAI_API_KEY', 'OPENAI_BASE_URL', 'HTTPS_PROXY', 'NO_PROXY'],
    terminalOnly: false, verifiedAgainst: null,
  },
  {
    id: 'gemini', label: 'Gemini CLI', binary: 'gemini',
    modes: { manual: [], 'auto-edit': ['--approval-mode', 'auto_edit'], yolo: ['--approval-mode', 'yolo'] },
    env: ['GEMINI_API_KEY', 'GOOGLE_API_KEY', 'HTTPS_PROXY', 'NO_PROXY'],
    terminalOnly: false, verifiedAgainst: null,
  },
  {
    id: 'opencode', label: 'OpenCode', binary: 'opencode',
    modes: { manual: [] },
    env: ['ANTHROPIC_API_KEY', 'OPENAI_API_KEY', 'HTTPS_PROXY', 'NO_PROXY'],
    terminalOnly: true, verifiedAgainst: null,
  },
];

/** Never forwarded even when an adapter or user configuration lists them. */
export const ENV_DENYLIST = [
  'LD_PRELOAD', 'LD_LIBRARY_PATH', 'LD_AUDIT', 'NODE_OPTIONS', 'NODE_PATH', 'BASH_ENV', 'ENV',
  'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_SSH_COMMAND', 'PROOT_TMP_DIR', 'PROOT_LOADER',
];

const ID = /^[a-z][a-z0-9-]{0,31}$/;
const ENV_NAME = /^[A-Z][A-Z0-9_]{0,63}$/;

export function isPermissionMode(value: unknown): value is PermissionMode {
  return value === 'manual' || value === 'auto-edit' || value === 'yolo';
}

export function resolveAdapter(id: unknown, extra: AdapterDef[] = []): AdapterDef {
  if (typeof id !== 'string' || !ID.test(id)) throw new Problem('Unknown agent adapter');
  const adapter = [...BUILTIN_ADAPTERS, ...extra].find(candidate => candidate.id === id);
  if (!adapter) throw new Problem('Unknown agent adapter');
  return adapter;
}

export function validateAdapter(value: unknown): AdapterDef {
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Problem('Invalid adapter definition');
  const candidate = value as Record<string, unknown>;
  const id = candidate.id, binary = candidate.binary, label = candidate.label;
  if (typeof id !== 'string' || !ID.test(id)) throw new Problem('Invalid adapter id');
  if (BUILTIN_ADAPTERS.some(builtin => builtin.id === id)) throw new Problem('Adapter id is reserved');
  if (typeof binary !== 'string' || !/^[A-Za-z0-9._-]{1,64}$/.test(binary)) throw new Problem('Invalid adapter binary');
  if (typeof label !== 'string' || label.length < 1 || label.length > 64) throw new Problem('Invalid adapter label');
  const modes = candidate.modes;
  if (!modes || typeof modes !== 'object' || Array.isArray(modes)) throw new Problem('Adapter needs a modes map');
  const normalized: Partial<Record<PermissionMode, string[]>> = {};
  for (const [mode, args] of Object.entries(modes)) {
    if (!isPermissionMode(mode)) throw new Problem(`Unsupported permission mode: ${mode}`);
    normalized[mode] = validateArgs(args, `mode ${mode}`);
  }
  const env = candidate.env ?? [];
  if (!Array.isArray(env) || env.length > 24 || !env.every(name => typeof name === 'string' && ENV_NAME.test(name))) {
    throw new Problem('Invalid adapter environment allowlist');
  }
  return {
    id, label, binary, modes: normalized, env: env as string[],
    terminalOnly: candidate.terminalOnly !== false,
    verifiedAgainst: null,
  };
}

export function validateArgs(value: unknown, what: string): string[] {
  if (!Array.isArray(value) || value.length > 16) throw new Problem(`Invalid argument list for ${what}`);
  for (const arg of value) {
    if (typeof arg !== 'string' || arg.length === 0 || arg.length > 256 || arg.includes('\u0000')) {
      throw new Problem(`Invalid argument for ${what}`);
    }
  }
  return value as string[];
}

export function permissionArgs(adapter: AdapterDef, mode: unknown): string[] {
  if (!isPermissionMode(mode)) throw new Problem('Unsupported permission mode');
  const args = adapter.modes[mode];
  if (!args) throw new Problem(`${adapter.label} does not support ${mode}`);
  return [...args];
}

/** Only allowlisted names, never the daemon's own secrets or loader hooks. */
export function agentEnv(adapter: AdapterDef, source: Record<string, string | undefined>): Record<string, string> {
  const allowed = new Set(adapter.env.filter(name => !ENV_DENYLIST.includes(name)));
  const out: Record<string, string> = {};
  for (const [name, value] of Object.entries(source)) {
    if (!allowed.has(name) || typeof value !== 'string' || value.includes('\u0000')) continue;
    out[name] = value;
  }
  return out;
}

export function agentArgv(adapter: AdapterDef, mode: unknown, extra: string[] = []): string[] {
  const argv = [adapter.binary, ...permissionArgs(adapter, mode), ...validateArgs(extra, 'extra arguments')];
  if (adapter.terminalOnly && (mode !== 'manual' || extra.length > 0)) {
    throw new Problem(`${adapter.label} only runs in manual terminal mode`);
  }
  return argv;
}

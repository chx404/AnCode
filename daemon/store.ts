import { DatabaseSync } from 'node:sqlite';
import { join } from 'node:path';
import type { Task } from './workspace.ts';
import type { SessionRecord } from './sessions.ts';

export function openStore(dir: string) {
  const db = new DatabaseSync(join(dir, 'orca.sqlite'));
  db.exec(`PRAGMA journal_mode = WAL;
    PRAGMA foreign_keys = ON;
    CREATE TABLE IF NOT EXISTS task (id TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT;
    CREATE TABLE IF NOT EXISTS event (
      seq INTEGER PRIMARY KEY AUTOINCREMENT, task_id TEXT NOT NULL REFERENCES task(id) ON DELETE CASCADE,
      ts TEXT NOT NULL, type TEXT NOT NULL, data TEXT NOT NULL
    ) STRICT;
    CREATE INDEX IF NOT EXISTS event_task_seq ON event(task_id, seq);
    CREATE TABLE IF NOT EXISTS session (
      id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES task(id) ON DELETE CASCADE, value TEXT NOT NULL
    ) STRICT;
    CREATE INDEX IF NOT EXISTS session_task ON session(task_id);`);
  const get = db.prepare('SELECT value FROM task WHERE id = ?');
  const all = db.prepare('SELECT value FROM task ORDER BY id');
  const insert = db.prepare('INSERT INTO task VALUES (?, ?)');
  const remove = db.prepare('DELETE FROM task WHERE id = ?');
  const event = db.prepare('INSERT INTO event(task_id, ts, type, data) VALUES (?, ?, ?, ?)');
  const read = db.prepare('SELECT seq, ts, type, data FROM event WHERE task_id = ? AND seq > ? ORDER BY seq LIMIT 100');
  const one = db.prepare('SELECT seq, ts, type, data FROM event WHERE task_id = ? AND seq = ?');
  const sessionGet = db.prepare('SELECT value FROM session WHERE id = ?');
  const sessionInsert = db.prepare('INSERT INTO session VALUES (?, ?, ?)');
  const sessionUpdate = db.prepare('UPDATE session SET value = ? WHERE id = ?');
  const sessionByTask = db.prepare('SELECT value FROM session WHERE task_id = ? ORDER BY rowid');
  const sessionAll = db.prepare('SELECT value FROM session ORDER BY rowid');
  const decode = (row: { value: unknown }) => JSON.parse(String(row.value)) as SessionRecord;
  return {
    get(id: string): Task | undefined { const row = get.get(id); return row ? JSON.parse(String(row.value)) : undefined; },
    list(): Task[] { return all.all().map(row => JSON.parse(String(row.value))); },
    insert(task: Task) { insert.run(task.id, JSON.stringify(task)); },
    remove(id: string) { remove.run(id); },
    event(id: string, type: string, data: unknown) {
      const ts = new Date().toISOString();
      const seq = Number(event.run(id, ts, type, JSON.stringify(data)).lastInsertRowid);
      return { seq, ts, type, data };
    },
    events(id: string, after: number) {
      return read.all(id, after).map(row => ({ ...row, data: JSON.parse(String(row.data)) }));
    },
    eventAt(id: string, seq: number) {
      const row = one.get(id, seq);
      return row ? { ...row, data: JSON.parse(String(row.data)) } : undefined;
    },
    insertSession(record: SessionRecord) { sessionInsert.run(record.id, record.taskId, JSON.stringify(record)); },
    updateSession(id: string, patch: Partial<SessionRecord>) {
      const current = sessionGet.get(id);
      if (!current) return;
      const next = { ...decode(current), ...patch, id };
      sessionUpdate.run(JSON.stringify(next), id);
    },
    getSession(id: string): SessionRecord | undefined {
      const row = sessionGet.get(id);
      return row ? decode(row) : undefined;
    },
    listSessions(taskId: string): SessionRecord[] { return sessionByTask.all(taskId).map(decode); },
    listPending(): SessionRecord[] { return sessionAll.all().map(decode); },
    close() { db.close(); },
  };
}

export type Store = ReturnType<typeof openStore>;

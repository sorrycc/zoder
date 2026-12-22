import type { Recorded } from './mock.ts';

const UUID = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/g;
const ZERO_KEYS = new Set(['duration_ms', 'duration_api_ms', 'retry_delay_ms', 'pid', 'end_time', 'durationMs']);
const TIME_KEYS = new Set(['timestamp', 'checked_at']);
/** init lists whose contents depend on features of later phases. */
const TYPE_ONLY = new Set(['tools', 'slash_commands', 'agents', 'skills']);
/** Frames that ALLOWED_DIFFS.md says one side does not send. */
const SKIPPED_FRAMES = new Set(['artifacts_update', 'hook_diagnostics', 'agents_md_size_warning']);
const SKIPPED_HEADERS = new Set(['user-agent', 'accept-encoding', 'connection', 'content-length', 'host']);
/** Context blocks added by later phases. */
const SKIPPED_BLOCKS = [
  '<system-reminder>\nAvailable agent types for the Agent tool:',
  '<system-reminder>\nThe following skills are available for use with the Skill tool:',
];

export interface Paths {
  cwd: string;
  home: string;
  port: number;
}

/** Where each side keeps its own files. */
const OWN_FILES: [RegExp, string][] = [
  [/(?:\/private)?\/tmp\/qwen-code-\d+\/[^/\s]+\/<uuid>\/tasks\//g, '<tasks>/'],
  [/<home>\/\.qodercli-zig\/tmp\/<uuid>\/tasks\//g, '<tasks>/'],
  [/<home>\/\.(?:qoder|qodercli-zig)\/projects\/[^/\s]+\/<uuid>\/tool-results\//g, '<results>/'],
  [/<home>\/\.qoder\/tmp\/[^/\s]+\/tool-outputs\/session-<uuid>\//g, '<results>/'],
  [/<home>\/\.(?:qoder|qodercli-zig)\/projects\/[^/\s]+\/<uuid>\.jsonl/g, '<transcript>'],
  // The Monitor tool does not exist here.
  [/To wait for a condition, use Monitor with [^)]*\)\. /g, ''],
];
/** Ids of background commands. */
const TASK = /\bb[0-9a-z]{8}\b(?=\.output|<|"|\.|\)|$)/g;

function text(raw: string, p: Paths): string {
  let s = raw.replaceAll(p.cwd, '<ws>').replaceAll(p.home, '<home>').replace(UUID, '<uuid>');
  for (const [pattern, name] of OWN_FILES) s = s.replace(pattern, name);
  return s
    .replace(TASK, '<task>')
    .replaceAll(p.cwd, '<ws>')
    .replaceAll(p.home, '<home>')
    .replaceAll(`127.0.0.1:${p.port}`, '<mock>')
    .replace(UUID, '<uuid>')
    .replace(/\bqodercli-zig\b/g, '<cli>')
    .replace(/( not found\.) Did you mean (one of: )?"[^?]*\?/g, '$1');
}

function walk(v: any, p: Paths, key = ''): any {
  if (typeof v === 'string') {
    if (key === 'session_id' || key === 'prompt_cache_key') return '<sid>';
    if (TIME_KEYS.has(key)) return '<time>';
    return text(v, p);
  }
  if (typeof v === 'number' && ZERO_KEYS.has(key)) return 0;
  if (Array.isArray(v)) return v.map((x) => walk(x, p));
  if (v && typeof v === 'object') {
    return Object.fromEntries(Object.keys(v).sort().map((k) => [k, walk(v[k], p, k)]));
  }
  return v;
}

const TASK_FRAMES = new Set(['background_tasks_changed', 'task_started', 'task_updated', 'task_notification']);

/**
 * `unordered`: frames about background tasks and compaction overtake the
 * messages in QC, so they are sorted and compared after the rest.
 */
export function frames(stdout: string, p: Paths, unordered = false): any[] {
  const all = parse(stdout, p);
  if (!unordered) return all;
  const late = (f: any) => f.type === 'system' && (TASK_FRAMES.has(f.subtype) || f.subtype === 'status');
  return [...all.filter((f) => !late(f)), ...all.filter(late).sort((a, b) => (JSON.stringify(a) < JSON.stringify(b) ? -1 : 1))];
}

function parse(stdout: string, p: Paths): any[] {
  return stdout
    .split('\n')
    .filter(Boolean)
    .map((line) => {
      try {
        return JSON.parse(line);
      } catch {
        return { unparsed: line };
      }
    })
    .filter((f) => !(f.type === 'system' && SKIPPED_FRAMES.has(f.subtype)))
    // QC can report the end of a compaction twice.
    .filter((f, i, all) => !(f.subtype === 'status' && f.status === null && all[i - 1]?.subtype === 'status' && all[i - 1].status === null))
    .map((f) => {
      const out = walk(f, p);
      if (out.type === 'system' && out.subtype === 'init') {
        for (const k of TYPE_ONLY) out[k] = Array.isArray(out[k]) ? '<list>' : out[k];
      }
      if (out.tool_use_result) delete out.tool_use_result.telemetryExecutionId;
      return out;
    });
}

export const plain = (s: string, p: Paths) => text(s, p);

/** The request without its tools, with the system prompt split off. */
export function request(r: Recorded, p: Paths): { path: string; headers: any; body: any; system: string[] } {
  const headers: Record<string, string> = {};
  for (const [k, v] of Object.entries(r.headers)) {
    if (!SKIPPED_HEADERS.has(k)) headers[k] = k === 'session-id' ? '<sid>' : v;
  }
  const body = structuredClone(r.body);
  if (!body || typeof body !== 'object') return { path: r.path, headers, body, system: [] };
  delete body.tools;
  const system: string[] = [];
  const textOf = (c: any): string[] =>
    typeof c === 'string' ? [c] : (c ?? []).filter((b: any) => typeof b.text === 'string').map((b: any) => b.text);
  const take = (holder: any, key: string) => {
    system.push(...textOf(holder[key]));
    const c = holder[key];
    // Keep the shape (and any cache markers) but not the text.
    holder[key] = Array.isArray(c) ? c.map((b: any) => ({ ...b, text: '<system>' })) : '<system>';
  };
  if (body.system) take(body, 'system');
  if (body.systemInstruction) take(body.systemInstruction, 'parts');
  for (const m of [...(body.messages ?? []), ...(Array.isArray(body.input) ? body.input : []), ...(body.contents ?? [])]) {
    if (m.role === 'system' || m.role === 'developer') take(m, 'content');
    for (const k of ['content', 'parts']) {
      if (Array.isArray(m[k])) {
        m[k] = m[k].filter((b: any) => !SKIPPED_BLOCKS.some((s) => typeof b.text === 'string' && b.text.startsWith(s)));
      }
    }
  }
  return { path: r.path, headers: walk(headers, p), body: walk(body, p), system: system.map((s) => text(s, p)) };
}

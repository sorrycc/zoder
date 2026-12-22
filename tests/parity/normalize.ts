import type { Recorded } from './mock.ts';

const UUID = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/g;
const ZERO_KEYS = new Set(['duration_ms', 'duration_api_ms', 'retry_delay_ms']);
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

function text(s: string, p: Paths): string {
  return s
    .replaceAll(p.cwd, '<ws>')
    .replaceAll(p.home, '<home>')
    .replaceAll(`127.0.0.1:${p.port}`, '<mock>')
    .replace(UUID, '<uuid>')
    .replace(/\bqodercli-zig\b/g, '<cli>')
    .replace(/ Did you mean one of: [^?]*\?/g, '');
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

export function frames(stdout: string, p: Paths): any[] {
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

import type { Recorded } from './mock.ts';

const UUID = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/g;
const ZERO_KEYS = new Set(['duration_ms', 'duration_api_ms', 'retry_delay_ms', 'pid', 'end_time', 'durationMs']);
const TIME_KEYS = new Set(['timestamp', 'checked_at']);
/** init lists whose contents depend on features of later phases. */
const TYPE_ONLY = new Set(['tools', 'slash_commands', 'agents']);
/** Skills that QC generates in code. */
const QC_SKILLS = new Set(['simplify', 'review', 'debug', 'quest', 'batch', 'mcp-config', 'loop', 'run', 'verify', 'run-skill-generator', 'deep-research']);
/** Frames that ALLOWED_DIFFS.md says one side does not send. */
const SKIPPED_FRAMES = new Set(['artifacts_update', 'agents_md_size_warning']);
const HOOK_FRAMES = new Set(['hook_started', 'hook_progress', 'hook_response']);
/** What QC adds to the input of hooks for its own server. */
const HOOK_EXTRAS = ['request_set_id', 'parent_request_set_id', 'parent_business_info'];
const SKIPPED_HEADERS = new Set(['user-agent', 'accept-encoding', 'connection', 'content-length', 'host']);
/** Lazy MCP meta-tools whose definitions are compared whenever zoder sends them. */
const MCP_META_TOOLS = new Set(['mcp_list', 'mcp_get', 'mcp_call']);
/** Tools that both sides have; the list of agents names those one must not use. */
const SHARED_TOOLS = new Set(['Agent', 'Bash', 'CreateGoal', 'CronCreate', 'CronDelete', 'CronList', 'Edit', 'EnterWorktree', 'ExitWorktree', 'GetGoal', 'Glob', 'Grep', 'Monitor', 'NotebookEdit', 'Read', 'ScheduleWakeup', 'SendMessage', 'Skill', 'TaskCreate', 'TaskGet', 'TaskList', 'TaskStop', 'TaskUpdate', 'UpdateGoal', 'WebFetch', 'Workflow', 'Write']);

export interface Paths {
  cwd: string;
  home: string;
  port: number;
  socksPort?: number;
  socksAuthPort?: number;
}

/** Where each side keeps its own files. */
const OWN_FILES: [RegExp, string][] = [
  [/\/tmp\/(?:qwen-code-mcp-blobs|qwen-mcp-outputs)\/[^.\s]+/g, '<blob>'],
  [/<home>\/\.qoder\/projects\/[^/\s]+\/<uuid>\/tool-results\/mcp__[^.\s]+/g, '<blob>'],
  [/(?:\.\.\/)+(?:(?:private\/)?tmp\/)?qwen-code-\d+\/[^/\s]+\/<uuid>\/tasks\//g, '<tasks>/'],
  [/(?:\/private)?\/tmp\/qwen-code-\d+\/[^/\s]+\/<uuid>\/tasks\//g, '<tasks>/'],
  [/(?:<home>|(?:\.\.\/)+home)\/\.qoder\/tmp\/<uuid>\/tasks\//g, '<tasks>/'],
  [/<home>\/\.qoder\/projects\/[^/\s]+\/<uuid>\/tool-results\//g, '<results>/'],
  [/<home>\/\.qoder\/tmp\/[^/\s]+\/<uuid>\/tool-results\//g, '<results>/'],
  [/<home>\/\.qoder\/tmp\/[^/\s]+\/tool-outputs\/session-<uuid>\//g, '<results>/'],
  [/<home>\/\.qoder\/projects\/[^/\s]+\/<uuid>\.jsonl/g, '<transcript>'],
  [/<home>\/\.qoder\/projects\/[^/\s]+\/<uuid>\/subagents\//g, '<subagents>/'],
  // Worktrees have the end of the agent id in their names.
  [/\bagent-([\w-]+)-[0-9a-f]{8}\b/g, 'agent-$1-<id>'],
  // What only this side tells about them; see "Worktrees of agents".
  [/\nThe main working tree is at [^\n]*(?=[^]*<\/worktree_context>)/g, ''],
  [/\n\nworktreePath: [^\n]*\nworktreeBranch: [^\n]*/g, ''],
  // The parent may read them, but not write there without a question.
  [/\n - Additional working directories: [^\n]*\/\.qoder\/worktrees\/[^\n]*/g, ''],
  [/(?:\n\n)?<system-reminder>\n# Environment update\n- Additional working directories added: [^\n]*\/\.qoder\/worktrees\/[^\n]*\n<\/system-reminder>\n?/g, ''],
  [/(?:\n\n| )(?:Note: the worktree starts from [^\n<]*|Do not add \.qoder\/worktrees\/ to Git\.)/g, ''],
  // Random cron IDs and local clock values in scheduling tool results.
  [/(Scheduled (?:recurring job|one-shot task) )[0-9a-f]{8}\b/g, '$1<cron-id>'],
  [/(Cancelled job )[0-9a-f]{8}\b/g, '$1<cron-id>'],
  [/(^|\n)[0-9a-f]{8}( — )/g, '$1<cron-id>$2'],
  [/(Next wakeup scheduled for )\d{2}:\d{2}:\d{2}\b/g, '$1<hms>'],
  [/\[Running scheduled task \([^)]+\)\]/g, '[Running scheduled task (<ts>)]'],
  // Goal IDs and wall-clock timestamps / seconds vary per run.
  [/\b\d{13}-[0-9a-f]{6}\b/g, '<goal-id>'],
  // Workflow run IDs and task IDs vary per run.
  [/\bwf_[0-9a-f-]{12}\b/g, '<wf-run>'],
  [/\bwf-[0-9a-f-]{12}\b/g, '<wf-task>'],
  [/"current_time":"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z"/g, '"current_time":"<time>"'],
  [/current time: \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z/g, 'current time: <time>'],
  [/"time_used_seconds":\d+/g, '"time_used_seconds":0'],
  [/time used: \d+s/g, 'time used: 0s'],
  [/\*\*Time:\*\* \d+s/g, '**Time:** 0s'],
  [/Time spent pursuing goal: \d+ seconds/g, 'Time spent pursuing goal: 0 seconds'],
  [/; time used: \d+ seconds/g, ''],
];
/** Ids of background commands. */
const TASK = /\bb[0-9a-z]{8}\b(?=\.output|<|"|\.|,|\)| \(|$)/g;
/** Ids of agents and of their runs. */
const AGENT = /\ba[0-9a-f]{16}\b/g;

/** Lists of agents without the one, and the tools, that only QC has. */
function agents(s: string): string {
  return s
    .replace(/^- statusline-setup: .*\n/gm, '')
    .replace(/(\(Tools: All tools except )([^)]*)\)/g, (_, head, list) => `${head}${list.split(', ').filter((n: string) => SHARED_TOOLS.has(n)).join(', ')})`)
    .replace(/(Available (?:types|agents): .*?)statusline-setup, /g, '$1');
}

/** Lists of skills without those of QC alone. QC's order is that of the file system. */
function skills(s: string): string {
  const shared = (names: string[]) => names.filter((n) => !QC_SKILLS.has(n.replace(/^(- |\/)/, '').replace(/:( .*)?$/, ''))).sort();
  return s
    .replace(/(available for use with the Skill tool[^\n]*\n\n)((?:- [^\n]*\n)+)/g, (_, head, list) => `${head}${shared(list.trimEnd().split('\n')).join('\n')}\n`)
    .replace(/(Available skills are: )([^\n"]*)/g, (_, head, list) => head + shared(list.split(', ')).join(', '))
    .replace(/The closest available command is \/([\w-]+)\. Ask the user before running it\. /g, (whole, name) => (QC_SKILLS.has(name) ? '' : whole))
    .replace(/(Slash commands available in this session: )([^.]*), and \d+ more\./g, (_, head, list) => `${head}${shared(list.split(', ')).join(', ')}, and more.`);
}

const HOOK_DATA_MARKER = '\nHook event data:\n';

function stripHookExtrasInText(s: string): string {
  const at = s.indexOf(HOOK_DATA_MARKER);
  if (at === -1) return s;
  const start = at + HOOK_DATA_MARKER.length;
  try {
    const parsed = JSON.parse(s.slice(start));
    if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
      for (const k of HOOK_EXTRAS) delete parsed[k];
      return s.slice(0, start) + JSON.stringify(parsed, null, 2);
    }
  } catch {}
  return s;
}

function text(raw0: string, p: Paths): string {
  const cleaned = stripHookExtrasInText(raw0);
  const raw = agents(cleaned.includes('ession') || cleaned.includes('kill') ? skills(cleaned) : cleaned);
  // The build of QC puts the product name in.
  let s = raw.replaceAll('Qwen Code', 'Qoder CLI').replaceAll(p.cwd, '<ws>').replaceAll(p.home, '<home>').replace(UUID, '<uuid>');
  for (const [pattern, name] of OWN_FILES) s = s.replace(pattern, name);
  let out = s
    .replace(TASK, '<task>')
    .replace(AGENT, '<agent>')
    .replace(/<duration_ms>\d+</g, '<duration_ms>0<')
    .replaceAll(p.cwd, '<ws>')
    .replaceAll(p.home, '<home>')
    .replaceAll(`127.0.0.1:${p.port}`, '<mock>')
    .replaceAll(`mock.invalid:${p.port}`, '<mock-remote>')
    .replace(UUID, '<uuid>')
    .replace(/\b(?:headless qodercli|zoder)\b/g, '<cli>')
    .replace(/( not found\.) Did you mean (one of: )?"[^?]*\?/g, '$1');
  if (p.socksPort) out = out.replaceAll(`127.0.0.1:${p.socksPort}`, '<socks>');
  if (p.socksAuthPort) out = out.replaceAll(`127.0.0.1:${p.socksAuthPort}`, '<socks-auth>');
  return out;
}

function walk(v: any, p: Paths, key = ''): any {
  if (typeof v === 'string') {
    if (key === 'session_id' || key === 'prompt_cache_key') return '<sid>';
    if (key === 'outputDir' && v.includes('qoder-pdf-')) return '<pdf-tmp>';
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

const TASK_FRAMES = new Set(['background_tasks_changed', 'task_started', 'task_progress', 'task_updated', 'task_notification']);

/**
 * `unordered`: frames about background tasks and compaction overtake the
 * messages in QC, so they are sorted and compared after the rest. Those of
 * agents that run at the same time are compared agent by agent.
 */
export function frames(stdout: string, p: Paths, unordered = false): any[] {
  const all = parse(stdout, p);
  if (!unordered) return all;
  const late = (f: any) => f.type === 'system' && (TASK_FRAMES.has(f.subtype) || HOOK_FRAMES.has(f.subtype) || f.subtype === 'status');
  const agent = (f: any) => f.parent_tool_use_id ?? '';
  const names = [...new Set(all.map(agent))].filter(Boolean).sort();
  return [
    ...all.filter((f) => !late(f) && !agent(f)),
    ...names.flatMap((n) => all.filter((f) => !late(f) && agent(f) === n)),
    ...all.filter(late).sort((a, b) => (JSON.stringify(a) < JSON.stringify(b) ? -1 : 1)),
  ];
}

const QC_UI_INFO_PREFIXES = ['Skill **', 'Goal set: ', 'Goal resumed: ', 'Note: "/goal set" is deprecated'];
const isQcUiInfoLine = (line: string | undefined) => !!line && QC_UI_INFO_PREFIXES.some((p) => line.startsWith(p));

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
    // QC prints non-JSON UI info lines on stdout when starting a skill or /goal.
    .filter((f) => !isQcUiInfoLine(f.unparsed) && !(f.type === 'system' && SKIPPED_FRAMES.has(f.subtype)))
    // `opening` checks that it comes; here an empty one would only shift every index.
    .filter((f) => !(f.subtype === 'hook_diagnostics' && f.diagnostics.length === 0))
    // QC can report the end of a compaction twice.
    .filter((f, i, all) => !(f.subtype === 'status' && f.status === null && all[i - 1]?.subtype === 'status' && all[i - 1].status === null))
    .map((f) => {
      const out = walk(f, p);
      if (out.type === 'system' && out.subtype === 'init') {
        for (const k of TYPE_ONLY) out[k] = Array.isArray(out[k]) ? '<list>' : out[k];
        out.skills = out.skills.filter((n: string) => !QC_SKILLS.has(n)).sort();
      }
      if (out.tool_use_result) delete out.tool_use_result.telemetryExecutionId;
      // Agents that one message starts are registered in any order by QC.
      if (out.subtype === 'background_tasks_changed') out.tasks.sort((a: any, b: any) => (a.description < b.description ? -1 : 1));
      if (out.subtype === 'task_started' && out.tools) out.tools = out.tools.filter((n: string) => SHARED_TOOLS.has(n)).sort();
      // A hook that prints its input shows what it was told.
      if (HOOK_FRAMES.has(out.subtype)) for (const k of ['stdout', 'output']) if (out[k]?.startsWith('{"session_id"')) out[k] = hookInput(f[k], p);
      return out;
    });
}

/** The kinds of frames up to the one after `hook_diagnostics`. */
export function opening(stdout: string): string[] {
  const out: string[] = [];
  for (const line of stdout.split('\n').filter(Boolean)) {
    if (isQcUiInfoLine(line)) continue;
    if (line[0] !== '{') return [];
    const f = JSON.parse(line);
    // Their position depends on timing.
    if (f.parent_tool_use_id || SKIPPED_FRAMES.has(f.subtype) || HOOK_FRAMES.has(f.subtype) || TASK_FRAMES.has(f.subtype) || f.subtype === 'status') continue;
    out.push(f.type === 'system' ? f.subtype : f.type);
    if (out[out.length - 2] === 'hook_diagnostics') return out;
  }
  return out;
}

function hookInput(raw: string, p: Paths): any {
  const v = walk(JSON.parse(raw), p);
  for (const k of HOOK_EXTRAS) delete v[k];
  // QC does not know the model yet when the user starts a skill.
  // or say which agent starts with it.
  if (v.tool_use_id?.startsWith('skill-')) for (const k of ['model', 'agent_id', 'agent_type']) delete v[k];
  if (v.mcp_context) delete v.mcp_context.plugin;
  if (v.tool_response) delete v.tool_response.telemetryExecutionId;
  return v;
}

export const plain = (s: string, p: Paths) => text(s, p);

/** The request with only the names of its tools, and the system prompt split off. */
export function request(r: Recorded, p: Paths, compareTools?: string[]): { route: string; path: string; headers: any; body: any; system: string[]; mcp_meta_tools: any[] } {
  const route = text(r.route, p);
  const headers: Record<string, string> = {};
  for (const [k, v] of Object.entries(r.headers)) {
    if (!SKIPPED_HEADERS.has(k)) headers[k] = k === 'session-id' ? '<sid>' : v;
  }
  const body = structuredClone(r.body);
  if (!body || typeof body !== 'object') return { route, path: r.path, headers, body, system: [], mcp_meta_tools: [] };
  // Those of MCP servers are the same on both sides; QC has more of the others.
  const mcp = (body.tools ?? []).filter((t: any) => t.function?.name.startsWith('mcp__'));
  const mcpMeta = (body.tools ?? [])
    .filter((t: any) => MCP_META_TOOLS.has(t.function?.name))
    .sort((a: any, b: any) => (a.function.name < b.function.name ? -1 : 1));
  const names = (body.tools ?? []).map((t: any) => t.function?.name).filter((n: string) => SHARED_TOOLS.has(n));
  const compared = compareTools?.length
    ? (body.tools ?? [])
        .filter((t: any) => compareTools.includes(t.function?.name))
        .map((t: any) => t.function)
        .sort((a: any, b: any) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0))
    : [];
  delete body.tools;
  if (mcp.length > 0) body.mcp_tools = mcp;
  if (names.length > 0) body.shared_tools = names;
  if (compared.length > 0) body.compared_tools = compared;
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
    // Of these nothing may be left; see OWN_FILES.
    else if (Array.isArray(m.content)) m.content = m.content.filter((b: any) => typeof b.text !== 'string' || text(b.text, p) !== '');
  }
  return { route, path: r.path, headers: walk(headers, p), body: walk(body, p), system: system.map((s) => text(s, p)), mcp_meta_tools: walk(mcpMeta, p) };
}

// Regenerates the data files taken from qodercli and ripgrep:
//
//   bun tests/parity/generate.ts [part...]
//
// QC_DIR points at the QC checkout. Tool texts come from a request QC really
// sends, so brand names and conditional paragraphs are already resolved.
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import { startMock } from './mock.ts';
import { chat } from './sse.ts';

const qcDir = process.env.QC_DIR ?? join(homedir(), 'Projects/qodercli');
const src = join(import.meta.dir, '../../src');
const brand = {
  BRAND_NAME: 'Qoder',
  BRAND_USER_CONFIG_DIR_NAME: '.qoder',
  BRAND_PROJECT_CONFIG_DIR_NAME: '.qoder',
  BRAND_ENV_PREFIX: 'QODER_',
  BRAND_FIXED_ENV_PREFIX: 'QODER_',
};
Object.assign(process.env, brand);
const save = (file: string, text: string) => writeFileSync(join(src, file), text);

// ---- tool definitions ---------------------------------------------------------

/** Lines about features that do not exist here. */
const dropped = [
  /use Monitor with an until-loop/,
  /agent-team teammate|agent spawned with a name/,
  /^- (To create a teammate|A session has one implicit team|Teammates form)/,
];

async function sentTools(env: Record<string, string> = {}, extraArgs: string[] = []): Promise<any[]> {
  const mock = startMock();
  mock.register('gen', [{ body: chat.text('ok') + chat.end() }]);
  const root = mkdtempSync(join(tmpdir(), 'qz-gen-'));
  const home = join(root, 'home');
  const ws = join(root, 'ws');
  mkdirSync(join(home, '.qoder'), { recursive: true });
  mkdirSync(ws);
  const providers = { gen: { baseUrl: `http://127.0.0.1:${mock.port}/gen`, apiKey: 'k', models: [{ model: 'm1' }] } };
  writeFileSync(join(home, '.qoder/settings.json'), JSON.stringify({ providers }));
  const child = Bun.spawn(['bun', join(qcDir, 'packages/cli/bin.ts'), '-p', 'hi', '-m', 'gen/m1', ...extraArgs], {
    cwd: ws, env: { PATH: process.env.PATH, HOME: home, ...brand, ...env }, stdin: 'ignore', stdout: 'ignore', stderr: 'inherit',
  });
  await child.exited;
  const sent = mock.requests('gen')[0].body.tools.map((t: any) => t.function);
  mock.stop();
  rmSync(root, { recursive: true, force: true });
  return sent;
}

/** Without teammates, their protocol, and other sessions. Agents have no names here. */
function sendMessage(t: any): any {
  const { to, summary } = t.parameters.properties;
  return {
    name: t.name,
    description: t.description
      .split('\n## Protocol responses')[0]
      .trimEnd()
      .replace('"to": "researcher"', '"to": "a1b2c3d4e5f60718a"')
      .replace('| `"researcher"` | Teammate by name |', '| `"a1b2c3d4e5f60718a"` | Agent by the `agentId` from its spawn result |')
      .replace(/Messages from teammates[^.]*\. /, "Messages are delivered automatically; you don't check an inbox. ")
      .replace(/Refer to agents by name.*?\(latest wins\)\. /, 'Refer to agents by `agentId`. It keeps working after an agent completes (a send resumes it from its transcript). '),
    parameters: {
      type: 'object',
      additionalProperties: false,
      properties: {
        to: { ...to, description: 'Recipient: the agentId of an agent, or "main"' },
        summary: { type: summary.type, description: 'A 5-10 word summary shown as a preview in the UI' },
        message: { type: 'string', description: 'Plain text message content.' },
      },
      required: ['to', 'message'],
    },
  };
}

async function tools() {
  const sent = await sentTools();
  // Without sessions agents never run in the background, and the tool says so.
  const alone = (await sentTools({ QODER_ENABLE_AGENT_SESSIONS: '0' })).find((t) => t.name === 'Agent');
  sent.push({ ...alone, name: 'Agent without sessions' });
  // SendMessage comes with teams, which do not exist here otherwise.
  const team = await sentTools({ QODER_AGENT_TEAMS: '1' });
  const plain = sent.find((t) => t.name === 'Agent');
  // The name of an agent is its type here, which several can have.
  const about = team.find((t) => t.name === 'Agent').description.replace("with the agent's ID or name;", "with the agent's ID;");
  sent.push({ name: 'Agent with messages', description: about, parameters: plain.parameters });
  sent.push(sendMessage(team.find((t) => t.name === 'SendMessage')));
  // Plan lifecycle tools are exposed only when an external approval surface exists.
  const interactive = await sentTools({}, ['--permission-prompt-tool', 'stdio', '-o', 'stream-json']);
  for (const planTool of ['EnterPlanMode', 'ExitPlanMode']) {
    const found = interactive.find((t) => t.name === planTool);
    if (found) sent.push(found);
  }
  const names = ['Agent', 'Agent without sessions', 'Agent with messages', 'Bash', 'Edit', 'EnterPlanMode', 'ExitPlanMode', 'Glob', 'Grep', 'NotebookEdit', 'Read', 'SendMessage', 'Skill', 'TaskCreate', 'TaskGet', 'TaskList', 'TaskStop', 'TaskUpdate', 'WebFetch', 'Write'];
  const out = names.map((name) => {
    const t = sent.find((x: any) => x.name === name);
    const description = t.description.split('\n').filter((l: string) => !dropped.some((d) => d.test(l))).join('\n');
    return { name, description, input_schema: t.parameters };
  });
  save('tools/definitions.json', JSON.stringify(out, null, 1) + '\n');
}

// ---- file types ---------------------------------------------------------------

function fileTypes() {
  const list = Bun.spawnSync(['rg', '--type-list']).stdout.toString().trim().split('\n');
  const types = Object.fromEntries(list.map((l) => [l.slice(0, l.indexOf(':')), l.slice(l.indexOf(':') + 1).trim().split(', ')]));
  save('tools/search/file_types.json', JSON.stringify(types) + '\n');
}

// ---- Unicode classes ----------------------------------------------------------

/** `\w`, `\d` and `\s` as ripgrep understands them. */
function unicodeRanges() {
  const classes = {
    word: /[\p{Alphabetic}\p{M}\p{Nd}\p{Pc}\p{Join_Control}]/u,
    digit: /\p{Nd}/u,
    space: /\p{White_Space}/u,
  };
  let text = '//! Code point ranges, generated by `tests/parity/generate.ts`.\n';
  for (const [name, re] of Object.entries(classes)) {
    const ranges: [number, number][] = [];
    for (let cp = 0; cp <= 0x10ffff; cp++) {
      if ((cp >= 0xd800 && cp <= 0xdfff) || !re.test(String.fromCodePoint(cp))) continue;
      const last = ranges[ranges.length - 1];
      if (last?.[1] === cp - 1) last[1] = cp;
      else ranges.push([cp, cp]);
    }
    text += `\n// zig fmt: off\npub const ${name} = [_][2]u32{\n`;
    for (let i = 0; i < ranges.length; i += 8) {
      text += `    ${ranges.slice(i, i + 8).map(([a, b]) => `.{ 0x${a.toString(16)}, 0x${b.toString(16)} }`).join(', ')},\n`;
    }
    text += '};\n// zig fmt: on\n';
  }
  save('base/unicode_ranges.zig', text);
}

// ---- read-only commands -------------------------------------------------------

/** What `readonly.zig` accepts. Entries with a callback need code there. */
const readOnly = [
  ...['diff', 'log', 'show', 'status', 'blame', 'ls-files', 'rev-parse', 'describe', 'branch', 'tag', 'remote', 'shortlog', 'merge-base', 'rev-list', 'cat-file', 'stash list', 'stash show', 'worktree list', 'grep'].map((x) => `git ${x}`),
  'ls', 'cat', 'head', 'tail', 'wc', 'stat', 'file', 'du', 'df', 'cut', 'diff', 'uniq', 'sort', 'realpath', 'readlink', 'tree', 'grep', 'rg', 'find',
  'sha256sum', 'sha1sum', 'md5sum', 'fd', 'fdfind', 'sed', 'jq',
  'pwd', 'echo', 'printf', 'true', 'false', 'date', 'uname', 'whoami', 'which', 'basename', 'dirname',
];

async function readOnlyFlags() {
  const m = await import(join(qcDir, 'packages/core/src/tools/shell-permissions/shellReadOnlyCommandConfigs.ts'));
  const out: Record<string, unknown> = {};
  for (const name of readOnly) {
    const spec = m.COMMAND_ALLOWLIST[name];
    if (!spec) {
      console.log(`no table entry: ${name}`);
      continue;
    }
    if (spec.additionalIsDangerousCallback) console.log(`callback: ${name}: ${spec.additionalIsDangerousCallback}`);
    out[name] = { flags: spec.safeFlags, double_dash: spec.respectsDoubleDash !== false };
  }
  for (const r of m.SIMPLE_READONLY_REGEXES) console.log(`regex: ${JSON.stringify(r, (_, v) => (v instanceof RegExp ? String(v) : v))}`);
  save('permission/shell/readonly_flags.json', JSON.stringify(out, null, 1) + '\n');
}

// ---- compaction prompt --------------------------------------------------------

async function compactPrompt() {
  const m = await import(join(qcDir, 'packages/core/src/compression-v2/compact-utils.ts'));
  const config = { getApprovedPlanPath: () => undefined, isPlanMode: () => false } as any;
  const text = m.buildCompactDirective(config, '{{extra}}');
  const short = m.buildCompactDirective(config, '{{extra}}', { key: 'p/qwen3-max', displayName: 'Qwen' });
  save('agent/prompt/compact.md', text);
  save('agent/prompt/compact_short.md', short);
  console.log(`compact prompts differ: ${text !== short}`);
}

// ---- built-in skills ----------------------------------------------------------

function builtinSkills() {
  for (const name of ['agent-creator', 'skill-creator', 'hook-config']) {
    const text = readFileSync(join(qcDir, `packages/core/src/skills/builtin/${name}/SKILL.md`), 'utf8');
    save(`skills/builtin/${name}.md`, text.replaceAll('QWEN_', 'QODER_').replaceAll('Qwen Code', 'Qoder CLI'));
  }
}

// ---- built-in agents ----------------------------------------------------------

/** The prompts depend on which of these tools an agent has: bit 0 is the first. */
const promptTools = ['Bash', 'Read', 'Glob', 'Grep'];

async function builtinAgents() {
  const at = (file: string) => import(join(qcDir, 'packages/core/src', file));
  const names = await at('tools/tool-names.ts');
  const list = [
    (await at('agents/builtin/general-purpose-agent.ts')).GeneralPurposeAgent({}),
    (await at('agents/builtin/explore-agent.ts')).ExploreAgent({}),
    (await at('agents/builtin/plan-agent.ts')).PlanAgent({}),
  ];
  const agents = list.map((d: any) => {
    const prompts: string[] = [];
    const variants = Array.from({ length: 1 << promptTools.length }, (_, mask) => {
      const text = d.getSystemPrompt({ config: {}, declaredToolNames: new Set(promptTools.filter((_, i) => mask & (1 << i))) });
      if (!prompts.includes(text)) prompts.push(text);
      return prompts.indexOf(text);
    });
    return { name: d.name, description: d.description, variants, prompts };
  });
  save('agent/builtin.json', JSON.stringify({ prompt_tools: promptTools, agents }, null, 1) + '\n');

  let text = '//! Names of tools that agents may or may not have, generated by\n//! `tests/parity/generate.ts` from QC `tools/tool-names.ts`.\n';
  const lists = {
    'No agent has these, except the main one.': ['never', names.FRESH_SUBAGENT_DISALLOWED_TOOLS],
    'All that agents in the background keep, besides MCP tools.': ['background', [...names.BACKGROUND_SUBAGENT_ALLOWED_TOOLS]],
    'What Explore and Plan do without.': ['read_only_denied', names.READ_ONLY_SUBAGENT_DISALLOWED_TOOLS],
  };
  for (const [about, [name, values]] of Object.entries(lists)) {
    const lines = [...new Set(values as string[])].map((x) => `    ${JSON.stringify(x)},\n`).join('');
    text += `\n/// ${about}\npub const ${name} = [_][]const u8{\n${lines}};\n`;
  }
  save('agent/tool_names.zig', text);
}

for (const dir of ['tools/search', 'permission/shell', 'skills/builtin']) mkdirSync(join(src, dir), { recursive: true });
const parts = { fileTypes, unicodeRanges, tools, readOnlyFlags, compactPrompt, builtinSkills, builtinAgents };
for (const [name, make] of Object.entries(parts)) if (process.argv.length < 3 || process.argv.includes(name)) await make();
process.exit(0);

// Regenerates the data files taken from qodercli and ripgrep:
//
//   bun tests/parity/generate.ts [part...]
//
// QC is the one of qc.ts. Tool texts come from a request QC really
// sends, so brand names and conditional paragraphs are already resolved.
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { domainToASCII, domainToUnicode } from 'node:url';
import { startMock } from './mock.ts';
import { qcCheckout } from './qc.ts';
import { chat } from './sse.ts';

const qcDir = qcCheckout().dir;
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
  /agent-team teammate|agent spawned with a name/,
  /^- (To create a teammate|A session has one implicit team|Teammates form)/,
];

async function sentTools(env: Record<string, string> = {}, extraArgs: string[] = [], stdinText?: string): Promise<any[]> {
  const mock = startMock();
  mock.register('gen', [{ body: chat.text('ok') + chat.end() }]);
  const root = mkdtempSync(join(tmpdir(), 'qz-gen-'));
  const home = join(root, 'home');
  const ws = join(root, 'ws');
  mkdirSync(join(home, '.qoder'), { recursive: true });
  mkdirSync(ws);
  const providers = { gen: { baseUrl: `http://127.0.0.1:${mock.port}/gen`, apiKey: 'k', models: [{ model: 'm1' }] } };
  writeFileSync(join(home, '.qoder/settings.json'), JSON.stringify({ providers }));
  const promptArgs = stdinText !== undefined ? [] : ['-p', 'hi'];
  const child = Bun.spawn(['bun', join(qcDir, 'packages/cli/bin.ts'), ...promptArgs, '-m', 'gen/m1', ...extraArgs], {
    cwd: ws,
    env: { PATH: process.env.PATH, HOME: home, ...brand, ...env },
    stdin: stdinText !== undefined ? new TextEncoder().encode(stdinText) : 'ignore',
    stdout: 'ignore',
    stderr: 'inherit',
  });
  await child.exited;
  const sent = mock.requests('gen')[0].body.tools.map((t: any) => t.function);
  mock.stop();
  rmSync(root, { recursive: true, force: true });
  return sent;
}

function replaceExact(text: string, from: string, to: string, label: string): string {
  if (!text.includes(from)) {
    throw new Error(`generate.ts: expected ${label} text not found (QC wording changed): ${JSON.stringify(from)}`);
  }
  return text.replace(from, to);
}

/** Without AskUserQuestion, which does not exist here. */
function enterPlanModeTool(t: any): any {
  let description = t.description;
  description = replaceExact(
    description,
    'If you would use AskUserQuestion to clarify the approach, use EnterPlanMode instead',
    'If you would ask the user to clarify the approach, use EnterPlanMode instead',
    'EnterPlanMode',
  );
  description = replaceExact(
    description,
    '5. Use AskUserQuestion if you need to clarify approaches',
    '5. Ask the user directly in your response if you need to clarify approaches',
    'EnterPlanMode',
  );
  if (description.includes('AskUserQuestion')) {
    throw new Error('generate.ts: EnterPlanMode description still mentions AskUserQuestion');
  }
  return { ...t, description };
}

/** Without AskUserQuestion, which does not exist here. */
function exitPlanModeTool(t: any): any {
  let description = t.description;
  description = replaceExact(
    description,
    '- If you have unresolved questions about requirements or approach, use AskUserQuestion first (in earlier phases)',
    '- If you have unresolved questions about requirements or approach, ask the user in your response first (in earlier phases)',
    'ExitPlanMode',
  );
  description = replaceExact(
    description,
    '**Important:** Do NOT use AskUserQuestion to ask "Is this plan okay?" or "Should I proceed?" - that\'s exactly what THIS tool does.',
    '**Important:** Do NOT ask "Is this plan okay?" or "Should I proceed?" in text - that\'s exactly what THIS tool does.',
    'ExitPlanMode',
  );
  description = replaceExact(
    description,
    'If unsure about auth method (OAuth, JWT, etc.), use AskUserQuestion first, then use exit plan mode tool after clarifying the approach.',
    'If unsure about auth method (OAuth, JWT, etc.), ask the user in your response first, then use exit plan mode tool after clarifying the approach.',
    'ExitPlanMode',
  );
  if (description.includes('AskUserQuestion')) {
    throw new Error('generate.ts: ExitPlanMode description still mentions AskUserQuestion');
  }
  return { ...t, description };
}

/** Without durable disk persistence and credit caps, which are refused here. */
function cronCreateTool(t: any): any {
  const props = t.parameters?.properties;
  if (!props || !('durable' in props) || !('maxCredits' in props) || !props.maxTurns?.description) {
    throw new Error('generate.ts: CronCreate schema changed (expected durable, maxCredits, and maxTurns)');
  }
  const { durable: _durable, maxCredits: _maxCredits, ...rest } = props;
  rest.maxTurns = {
    ...rest.maxTurns,
    description: replaceExact(
      rest.maxTurns.description,
      " Counted over the task's whole life, not per session, so a restart does not reset it.",
      '',
      'CronCreate.maxTurns',
    ),
  };
  const parameters = { ...t.parameters, properties: rest };
  const paramsJson = JSON.stringify(parameters);
  if (t.description.includes('durable') || t.description.includes('maxCredits') || paramsJson.includes('durable') || paramsJson.includes('maxCredits')) {
    throw new Error('generate.ts: CronCreate still mentions durable or maxCredits');
  }
  return { ...t, parameters };
}

/** Without credit caps, which are refused here. */
function scheduleWakeupTool(t: any): any {
  const props = t.parameters?.properties;
  if (!props || !('maxCredits' in props)) {
    throw new Error('generate.ts: ScheduleWakeup schema changed (expected maxCredits)');
  }
  const { maxCredits: _maxCredits, ...rest } = props;
  const parameters = { ...t.parameters, properties: rest };
  if (t.description.includes('maxCredits') || JSON.stringify(parameters).includes('maxCredits')) {
    throw new Error('generate.ts: ScheduleWakeup still mentions maxCredits');
  }
  return { ...t, parameters };
}

/** Without the WebSocket source, which is not supported here. */
function monitorTool(t: any, name = t.name): any {
  const { ws: _ws, ...properties } = t.parameters.properties;
  return {
    name,
    description: t.description.split('\n**ws source**')[0].trimEnd(),
    parameters: {
      ...t.parameters,
      properties,
    },
  };
}

/** Without teammates or named background agents, which do not exist here. */
function taskStopTool(t: any): any {
  return {
    ...t,
    parameters: {
      ...t.parameters,
      properties: {
        ...t.parameters.properties,
        task_id: {
          ...t.parameters.properties.task_id,
          description: 'The ID of the background task to stop.',
        },
      },
    },
  };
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
  const enterPlan = interactive.find((t) => t.name === 'EnterPlanMode');
  if (!enterPlan) throw new Error('generate.ts: EnterPlanMode missing from QC interactive tools');
  sent.push(enterPlanModeTool(enterPlan));
  const exitPlan = interactive.find((t) => t.name === 'ExitPlanMode');
  if (!exitPlan) throw new Error('generate.ts: ExitPlanMode missing from QC interactive tools');
  sent.push(exitPlanModeTool(exitPlan));
  // CronCreate and ScheduleWakeup omit unsupported durable and maxCredits parameters.
  const cronCreate = sent.find((t) => t.name === 'CronCreate');
  if (!cronCreate) throw new Error('generate.ts: CronCreate missing from QC tools');
  Object.assign(cronCreate, cronCreateTool(cronCreate));
  const scheduleWakeup = sent.find((t) => t.name === 'ScheduleWakeup');
  if (!scheduleWakeup) throw new Error('generate.ts: ScheduleWakeup missing from QC tools');
  Object.assign(scheduleWakeup, scheduleWakeupTool(scheduleWakeup));
  // Monitor has a 10m cap in single-shot -p and a 30m cap in stream-json / SDK sessions.
  const monitorPrint = sent.find((t) => t.name === 'Monitor');
  if (monitorPrint) Object.assign(monitorPrint, monitorTool(monitorPrint));
  const taskStop = sent.find((t) => t.name === 'TaskStop');
  if (taskStop) Object.assign(taskStop, taskStopTool(taskStop));
  const streamLine = JSON.stringify({ type: 'user', message: { role: 'user', content: 'hi' } }) + '\n';
  const streamSent = await sentTools({}, ['-p', '--input-format', 'stream-json', '-o', 'stream-json'], streamLine);
  const monitorStream = streamSent.find((t) => t.name === 'Monitor');
  if (monitorStream) sent.push(monitorTool(monitorStream, 'Monitor stream'));
  const names = ['Agent', 'Agent without sessions', 'Agent with messages', 'Bash', 'CreateGoal', 'CronCreate', 'CronDelete', 'CronList', 'Edit', 'EnterPlanMode', 'EnterWorktree', 'ExitPlanMode', 'ExitWorktree', 'GetGoal', 'Glob', 'Grep', 'Monitor', 'Monitor stream', 'NotebookEdit', 'Read', 'ScheduleWakeup', 'SendMessage', 'Skill', 'TaskCreate', 'TaskGet', 'TaskList', 'TaskStop', 'TaskUpdate', 'UpdateGoal', 'WebFetch', 'Write'];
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

// ---- Unicode NFC tables -------------------------------------------------------

/** Tables for UAX #15 NFC (excluding algorithmic Hangul syllables). */
function unicodeNfc() {
  const isHangul = (cp: number) => cp >= 0xac00 && cp <= 0xd7a3;
  const U0345 = '\u0345'; // CCC 240
  const U0334 = '\u0334'; // CCC 1

  const nzCcc: number[] = [];
  for (let cp = 0x80; cp <= 0x10ffff; cp++) {
    if ((cp >= 0xd800 && cp <= 0xdfff) || isHangul(cp)) continue;
    const s = String.fromCodePoint(cp);
    if (s.normalize('NFD') !== s) continue;
    if ((U0345 + s).normalize('NFD') !== U0345 + s || (s + U0334).normalize('NFD') !== s + U0334) {
      nzCcc.push(cp);
    }
  }

  // Group non-zero CCC code points into ascending canonical ordering classes.
  const classes: { rep: number; cps: number[] }[] = [];
  for (const cp of nzCcc) {
    const s = String.fromCodePoint(cp);
    let lo = 0;
    let hi = classes.length;
    let found = -1;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      const r = String.fromCodePoint(classes[mid].rep);
      if ((r + s).normalize('NFD') === s + r) hi = mid;
      else if ((s + r).normalize('NFD') === r + s) lo = mid + 1;
      else {
        found = mid;
        break;
      }
    }
    if (found >= 0) classes[found].cps.push(cp);
    else classes.splice(lo, 0, { rep: cp, cps: [cp] });
  }
  const cccList: [number, number][] = [];
  classes.forEach((cls, idx) => {
    for (const cp of cls.cps) cccList.push([cp, idx + 1]);
  });
  cccList.sort((a, b) => a[0] - b[0]);
  const cccRanges: [number, number, number][] = [];
  for (const [cp, rank] of cccList) {
    const last = cccRanges[cccRanges.length - 1];
    if (last && last[1] + 1 === cp && last[2] === rank) last[1] = cp;
    else cccRanges.push([cp, cp, rank]);
  }

  // Canonical full NFD decompositions and canonical composition pairs.
  const bmpDecompIdx: [number, number][] = []; // [cp, (offset << 2) | (len - 1)]
  const bmpPool: number[] = [];
  const extDecompIdx: [number, number][] = []; // [cp, (offset << 2) | (len - 1)]
  const extPool: number[] = [];
  const bmpComps: [number, number, number][] = [];
  const extComps: [number, number, number][] = [];

  for (let cp = 0x80; cp <= 0x10ffff; cp++) {
    if ((cp >= 0xd800 && cp <= 0xdfff) || isHangul(cp)) continue;
    const s = String.fromCodePoint(cp);
    const d = s.normalize('NFD');
    if (d === s) continue;
    const pts = [...d].map((ch) => ch.codePointAt(0)!);
    if (pts.length > 4) throw new Error(`unexpected NFD length ${pts.length} for U+${cp.toString(16)}`);
    if (cp <= 0xffff && pts.every((x) => x <= 0xffff)) {
      const off = bmpPool.length;
      bmpPool.push(...pts);
      bmpDecompIdx.push([cp, (off << 2) | (pts.length - 1)]);
    } else {
      if (cp <= 0xffff) throw new Error(`unexpected BMP->non-BMP decomposition for U+${cp.toString(16)}`);
      const off = extPool.length;
      extPool.push(...pts);
      extDecompIdx.push([cp, (off << 2) | (pts.length - 1)]);
    }
    if (pts.length >= 2) {
      const firstPts = [...String.fromCodePoint(...pts.slice(0, -1)).normalize('NFC')].map((ch) => ch.codePointAt(0)!);
      const second = pts[pts.length - 1];
      if (firstPts.length === 1 && String.fromCodePoint(firstPts[0], second).normalize('NFC') === s) {
        const first = firstPts[0];
        if (first <= 0xffff && second <= 0xffff && cp <= 0xffff) bmpComps.push([first, second, cp]);
        else extComps.push([first, second, cp]);
      }
    }
  }
  bmpComps.sort((a, b) => a[0] - b[0] || a[1] - b[1]);
  extComps.sort((a, b) => a[0] - b[0] || a[1] - b[1]);

  if (classes.length > 63) throw new Error(`too many CCC classes: ${classes.length}`);
  if (bmpPool.length >= 1 << 14) throw new Error(`bmp_pool overflow: ${bmpPool.length}`);
  if (extPool.length >= 1 << 14) throw new Error(`ext_pool overflow: ${extPool.length}`);

  let text = '//! Unicode NFC tables, generated by `tests/parity/generate.ts`.\n\n';
  text += 'pub const CccRange = packed struct(u32) { start: u21, count_minus_1: u5, rank: u6 };\n';
  text += 'pub const BmpDecomp = struct { cp: u16, meta: u16 };\n';
  text += 'pub const ExtDecomp = struct { cp: u24, meta: u16 };\n';
  text += 'pub const BmpComp = struct { a: u16, b: u16, c: u16 };\n';
  text += 'pub const ExtComp = struct { a: u24, b: u24, c: u24 };\n';

  // Split any CCC range longer than 32 so count_minus_1 fits in u5 (1..32).
  const splitCcc: [number, number, number][] = [];
  for (const [start, end, rank] of cccRanges) {
    for (let cur = start; cur <= end; cur += 32) {
      const chunkEnd = Math.min(end, cur + 31);
      splitCcc.push([cur, chunkEnd - cur, rank]);
    }
  }
  text += '\n// zig fmt: off\npub const ccc_ranges = [_]CccRange{\n';
  for (let i = 0; i < splitCcc.length; i += 6) {
    text += `    ${splitCcc.slice(i, i + 6).map(([s, c, r]) => `.{ .start = 0x${s.toString(16)}, .count_minus_1 = ${c}, .rank = ${r} }`).join(', ')},\n`;
  }
  text += '};\n';

  text += '\npub const bmp_decomp = [_]BmpDecomp{\n';
  for (let i = 0; i < bmpDecompIdx.length; i += 6) {
    text += `    ${bmpDecompIdx.slice(i, i + 6).map(([cp, m]) => `.{ .cp = 0x${cp.toString(16)}, .meta = 0x${m.toString(16)} }`).join(', ')},\n`;
  }
  text += '};\n';

  text += '\npub const bmp_pool = [_]u16{\n';
  for (let i = 0; i < bmpPool.length; i += 12) {
    text += `    ${bmpPool.slice(i, i + 12).map((x) => `0x${x.toString(16)}`).join(', ')},\n`;
  }
  text += '};\n';

  text += '\npub const ext_decomp = [_]ExtDecomp{\n';
  for (let i = 0; i < extDecompIdx.length; i += 6) {
    text += `    ${extDecompIdx.slice(i, i + 6).map(([cp, m]) => `.{ .cp = 0x${cp.toString(16)}, .meta = 0x${m.toString(16)} }`).join(', ')},\n`;
  }
  text += '};\n';

  text += '\npub const ext_pool = [_]u24{\n';
  for (let i = 0; i < extPool.length; i += 10) {
    text += `    ${extPool.slice(i, i + 10).map((x) => `0x${x.toString(16)}`).join(', ')},\n`;
  }
  text += '};\n';

  text += '\npub const bmp_comp = [_]BmpComp{\n';
  for (let i = 0; i < bmpComps.length; i += 4) {
    text += `    ${bmpComps.slice(i, i + 4).map(([a, b, c]) => `.{ .a = 0x${a.toString(16)}, .b = 0x${b.toString(16)}, .c = 0x${c.toString(16)} }`).join(', ')},\n`;
  }
  text += '};\n';

  text += '\npub const ext_comp = [_]ExtComp{\n';
  for (let i = 0; i < extComps.length; i += 3) {
    text += `    ${extComps.slice(i, i + 3).map(([a, b, c]) => `.{ .a = 0x${a.toString(16)}, .b = 0x${b.toString(16)}, .c = 0x${c.toString(16)} }`).join(', ')},\n`;
  }
  text += '};\n// zig fmt: on\n';
  save('base/unicode_nfc_data.zig', text);
}

// ---- Unicode IDNA (UTS #46) tables --------------------------------------------

/** Non-transitional UTS #46 mapping, ignored, and disallowed tables for IDNA ToASCII. */
function unicodeIdna() {
  const single: [number, number][] = [];
  const multi: [number, number, number][] = [];
  const multiPool: number[] = [];
  const ignored: number[] = [];
  const disallowed: [number, number][] = [];
  let disStart = -1;

  for (let cp = 0x80; cp <= 0x10ffff; cp++) {
    if (cp >= 0xd800 && cp <= 0xdfff) {
      if (disStart === -1) disStart = cp;
      continue;
    }
    const ch = String.fromCodePoint(cp);
    const ascii = domainToASCII(`q${ch}q`);
    if (!ascii) {
      if (disStart === -1) disStart = cp;
      continue;
    }
    if (disStart !== -1) {
      disallowed.push([disStart, cp - 1]);
      disStart = -1;
    }
    if (ascii === 'qq') {
      ignored.push(cp);
      continue;
    }
    const uni = ascii.includes('xn--') ? domainToUnicode(ascii) : ascii;
    if (!uni.startsWith('q') || !uni.endsWith('q')) {
      throw new Error(`unexpected UTS #46 probe mismatch for U+${cp.toString(16)}: ${ascii} -> ${uni}`);
    }
    const inner = uni.slice(1, -1);
    if (inner === ch.normalize('NFC')) continue;
    const cps = [...inner].map((c) => c.codePointAt(0)!);
    if (cps.length === 1) {
      single.push([cp, cps[0]]);
    } else {
      const off = multiPool.length;
      multiPool.push(...cps);
      multi.push([cp, off, cps.length]);
    }
  }
  if (disStart !== -1) disallowed.push([disStart, 0x10ffff]);

  const singleRuns: [number, number, number][] = [];
  for (const [cp, dst] of single) {
    const delta = dst - cp;
    const last = singleRuns[singleRuns.length - 1];
    if (last && last[0] + last[1] === cp && last[2] === delta && last[1] < 255) last[1]++;
    else singleRuns.push([cp, 1, delta]);
  }

  const ignoredRuns: [number, number][] = [];
  for (const cp of ignored) {
    const last = ignoredRuns[ignoredRuns.length - 1];
    if (last && last[1] + 1 === cp) last[1] = cp;
    else ignoredRuns.push([cp, cp]);
  }

  let text = '//! UTS #46 non-transitional IDNA tables, generated by `tests/parity/generate.ts`.\n\n';
  text += 'pub const SingleRun = struct { start: u24, len: u8, delta: i24 };\n';
  text += 'pub const MultiMap = struct { cp: u24, off: u16, len: u8 };\n';
  text += 'pub const Range = struct { start: u24, end: u24 };\n';

  text += '\n// zig fmt: off\npub const single_runs = [_]SingleRun{\n';
  for (let i = 0; i < singleRuns.length; i += 4) {
    text += `    ${singleRuns.slice(i, i + 4).map(([s, l, d]) => `.{ .start = 0x${s.toString(16)}, .len = ${l}, .delta = ${d} }`).join(', ')},\n`;
  }
  text += '};\n';

  text += '\npub const multi_maps = [_]MultiMap{\n';
  for (let i = 0; i < multi.length; i += 4) {
    text += `    ${multi.slice(i, i + 4).map(([cp, off, len]) => `.{ .cp = 0x${cp.toString(16)}, .off = ${off}, .len = ${len} }`).join(', ')},\n`;
  }
  text += '};\n';

  text += '\npub const multi_pool = [_]u24{\n';
  for (let i = 0; i < multiPool.length; i += 10) {
    text += `    ${multiPool.slice(i, i + 10).map((x) => `0x${x.toString(16)}`).join(', ')},\n`;
  }
  text += '};\n';

  text += '\npub const ignored_ranges = [_]Range{\n';
  for (let i = 0; i < ignoredRuns.length; i += 5) {
    text += `    ${ignoredRuns.slice(i, i + 5).map(([s, e]) => `.{ .start = 0x${s.toString(16)}, .end = 0x${e.toString(16)} }`).join(', ')},\n`;
  }
  text += '};\n';

  text += '\npub const disallowed_ranges = [_]Range{\n';
  for (let i = 0; i < disallowed.length; i += 5) {
    text += `    ${disallowed.slice(i, i + 5).map(([s, e]) => `.{ .start = 0x${s.toString(16)}, .end = 0x${e.toString(16)} }`).join(', ')},\n`;
  }
  text += '};\n// zig fmt: on\n';
  save('base/idna_data.zig', text);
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

// ---- settings validation schema -----------------------------------------------

/** Compact JSON validation schema mirroring QC's `buildSettingsZodSchema`. */
async function settingsSchema() {
  const script = `
import { SETTINGS_DEFAULTS } from './packages/cli/src/config/settingsSchema.ts';
import { QoderSettingsService } from './packages/qoder/settings/qoderSettingsService.ts';
import { getRemovedCustomProviderFieldMessage } from './packages/core/src/provider/custom/parser.ts';

const service = new QoderSettingsService();
let schema, references;
try {
  schema = service.getSchema(SETTINGS_DEFAULTS);
  references = service.getSchemaReferences(SETTINGS_DEFAULTS);
} finally {
  await service.dispose();
}

const copyBounds = (src, dst) => {
  for (const k of ['minimum', 'exclusiveMinimum', 'maximum', 'exclusiveMaximum']) {
    if (typeof src?.[k] === 'number') dst[k] = src[k];
  }
};

const fromJsonSchema = (def) => {
  if (!def || typeof def !== 'object') return {};
  if (typeof def.ref === 'string') return { ref: def.ref };
  if (Array.isArray(def.anyOf)) return { anyOf: def.anyOf.map(fromJsonSchema) };
  const out = {};
  if (typeof def.type === 'string') out.type = def.type;
  if (Array.isArray(def.enum)) out.enum = def.enum;
  copyBounds(def, out);
  if (def.type === 'array' && def.items) out.items = fromJsonSchema(def.items);
  if (def.type === 'object') {
    if (def.properties) {
      out.properties = Object.fromEntries(Object.entries(def.properties).map(([k, v]) => [k, fromJsonSchema(v)]));
    }
    if (Array.isArray(def.required) && def.required.length > 0) out.required = def.required;
    if (def.additionalProperties === false) out.additionalProperties = false;
    else if (def.additionalProperties && typeof def.additionalProperties === 'object') {
      out.additionalProperties = fromJsonSchema(def.additionalProperties);
    }
  }
  return out;
};

const fromCollection = (col) => {
  if (!col || typeof col !== 'object') return {};
  if (typeof col.ref === 'string') return { ref: col.ref };
  switch (col.type) {
    case 'string':
    case 'boolean':
      return { type: col.type };
    case 'number': {
      const out = { type: 'number' };
      copyBounds(col, out);
      return out;
    }
    case 'enum':
      return { enum: (col.options ?? []).map((o) => o.value) };
    case 'array':
      if (col.properties) {
        return {
          type: 'array',
          items: {
            type: 'object',
            properties: Object.fromEntries(Object.entries(col.properties).map(([k, v]) => [k, fromDefinition(v)])),
          },
        };
      }
      return { type: 'array' };
    case 'object': {
      const out = { type: 'object' };
      if (col.properties) {
        out.properties = Object.fromEntries(Object.entries(col.properties).map(([k, v]) => [k, fromDefinition(v)]));
      }
      if (Array.isArray(col.forbiddenProperties) && col.forbiddenProperties.length > 0) {
        out.forbidden = Object.fromEntries(col.forbiddenProperties.map((k) => [k, getRemovedCustomProviderFieldMessage(k)]));
      }
      return out;
    }
    default:
      return {};
  }
};

const fromDefinition = (def) => {
  if (!def || typeof def !== 'object') return {};
  if (typeof def.ref === 'string') return { ref: def.ref };
  switch (def.type) {
    case 'string':
    case 'boolean':
      return { type: def.type };
    case 'number': {
      const out = { type: 'number' };
      copyBounds(def, out);
      return out;
    }
    case 'enum':
      return { enum: (def.options ?? []).map((o) => o.value) };
    case 'array':
      return def.items ? { type: 'array', items: fromCollection(def.items) } : { type: 'array' };
    case 'object': {
      const out = { type: 'object' };
      if (def.properties) {
        out.properties = Object.fromEntries(Object.entries(def.properties).map(([k, v]) => [k, fromDefinition(v)]));
      }
      if (def.additionalProperties) {
        out.additionalProperties = fromCollection(def.additionalProperties);
      }
      return out;
    }
    default:
      return {};
  }
};

const defs = Object.fromEntries(Object.entries(references.definitions).map(([k, v]) => [k, fromJsonSchema(v)]));
const root = {
  type: 'object',
  properties: Object.fromEntries(Object.entries(schema).map(([k, v]) => [k, fromDefinition(v)])),
};
process.stdout.write(JSON.stringify({ defs, root }) + '\\n');
`;
  const proc = Bun.spawnSync(['bun', '--tsconfig-override', 'packages/cli/tsconfig.json', '-e', script], { cwd: qcDir, env: { ...process.env, ...brand } });
  if (proc.exitCode !== 0) {
    throw new Error(`settingsSchema failed: ${proc.stderr.toString()}`);
  }
  save('config/settings_schema.json', proc.stdout.toString());
}

for (const dir of ['config', 'tools/search', 'permission/shell', 'skills/builtin']) mkdirSync(join(src, dir), { recursive: true });
const parts = { fileTypes, unicodeRanges, unicodeNfc, unicodeIdna, tools, readOnlyFlags, compactPrompt, builtinSkills, builtinAgents, settingsSchema };
for (const [name, make] of Object.entries(parts)) if (process.argv.length < 3 || process.argv.includes(name)) await make();
process.exit(0);

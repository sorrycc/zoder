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

function dropUnsupported(text: string): string {
  return text.split('\n').filter((l) => !dropped.some((d) => d.test(l))).join('\n');
}

function requireReplaceOnce(text: string, target: string, replacement: string, label: string): string {
  if (!target) throw new Error(`${label}: empty target`);
  const first = text.indexOf(target);
  if (first < 0) throw new Error(`${label}: expected text not found in QC output`);
  if (text.indexOf(target, first + 1) >= 0) throw new Error(`${label}: expected text matched more than once`);
  return text.slice(0, first) + replacement + text.slice(first + target.length);
}

function assertEqual(got: string, want: string, label: string): void {
  if (got === want) return;
  let i = 0;
  while (i < got.length && i < want.length && got[i] === want[i]) i++;
  const ctxGot = JSON.stringify(got.slice(Math.max(0, i - 30), i + 60));
  const ctxWant = JSON.stringify(want.slice(Math.max(0, i - 30), i + 60));
  throw new Error(`${label}: mismatch at byte ${i}\n  got:  ${ctxGot}\n  want: ${ctxWant}`);
}

interface DynamicSlot {
  tools: string[];
  anchor: string;
  variants: number[];
  phrases: string[];
}

interface DynamicDesc {
  empty?: string;
  yolo_strip?: string;
  slots: DynamicSlot[];
}

function diffSpan(tools: string[], outputs: string[], baseMask: number, label: string): DynamicSlot {
  const expected = 1 << tools.length;
  if (outputs.length !== expected) throw new Error(`${label}: expected ${expected} variants, got ${outputs.length}`);
  const base = outputs[baseMask];
  let pre = base.length;
  let suf = base.length;
  for (const s of outputs) {
    let p = 0;
    const maxP = Math.min(pre, s.length);
    while (p < maxP && base[p] === s[p]) p++;
    pre = p;
  }
  for (const s of outputs) {
    let k = 0;
    const maxS = Math.min(suf, base.length - pre, s.length - pre);
    while (k < maxS && base[base.length - 1 - k] === s[s.length - 1 - k]) k++;
    suf = k;
  }
  const raw = outputs.map((s) => s.slice(pre, s.length - suf));
  const anchor = raw[baseMask];
  if (!anchor) throw new Error(`${label}: empty anchor`);
  if (base.indexOf(anchor) !== base.lastIndexOf(anchor)) throw new Error(`${label}: anchor is not unique in base description`);
  const phrases: string[] = [];
  const variants = raw.map((p) => {
    const idx = phrases.indexOf(p);
    if (idx >= 0) return idx;
    phrases.push(p);
    return phrases.length - 1;
  });
  for (let mask = 0; mask < outputs.length; mask++) {
    const rebuilt = requireReplaceOnce(base, anchor, phrases[variants[mask]], `${label}[${mask}]`);
    assertEqual(rebuilt, outputs[mask], `${label}[${mask}]`);
  }
  return { tools, anchor, variants, phrases };
}

function applyDynamic(base: string, dyn: DynamicDesc, available: ReadonlySet<string>, stripYolo = false): string {
  let out = base;
  if (stripYolo && dyn.yolo_strip) {
    out = requireReplaceOnce(out, dyn.yolo_strip, '', 'applyDynamic(yolo_strip)');
  }
  for (const slot of dyn.slots) {
    let mask = 0;
    for (let i = 0; i < slot.tools.length; i++) {
      if (available.has(slot.tools[i])) mask |= 1 << i;
    }
    const phrase = slot.phrases[slot.variants[mask]];
    if (phrase !== slot.anchor && (!stripYolo || !dyn.yolo_strip?.includes(slot.anchor))) {
      out = requireReplaceOnce(out, slot.anchor, phrase, `applyDynamic(${slot.tools.join(',')})`);
    }
  }
  return out;
}

function findTool(list: any[], name: string, label: string): any {
  const found = list.find((t: any) => t.name === name);
  if (!found) throw new Error(`${label}: tool "${name}" missing from QC request`);
  return found;
}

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
  const exitCode = await child.exited;
  const reqs = mock.requests('gen');
  mock.stop();
  rmSync(root, { recursive: true, force: true });
  if (exitCode !== 0) {
    throw new Error(`QC exited with ${exitCode} for args=${JSON.stringify(extraArgs)} env=${JSON.stringify(env)}`);
  }
  if (reqs.length === 0) {
    throw new Error(`QC sent no model request for args=${JSON.stringify(extraArgs)} env=${JSON.stringify(env)}`);
  }
  return reqs[0].body.tools.map((t: any) => t.function);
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
  const marker = '\n**ws source**';
  if (!t.description.includes(marker)) throw new Error(`Monitor(${name}): expected "${marker}" section`);
  const { ws: _ws, ...properties } = t.parameters.properties;
  return {
    name,
    description: t.description.split(marker)[0].trimEnd(),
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

/** Without plugin skills and directory-scoped skills, neither of which exist here. */
function skillTool(t: any): any {
  const unsupported =
    ' Plugin skills use `plugin:skill`. Directory-scoped skills are listed with a path prefix (`apps/web:deploy`); when both scoped and unscoped variants of a name exist, pick the one whose directory contains the files you\'re working on (most specific wins; unscoped otherwise).';
  return {
    ...t,
    description: requireReplaceOnce(t.description, unsupported, '', 'Skill plugin/directory-scoped guidance'),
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
  const planArgs = ['--permission-prompt-tool', 'stdio', '-o', 'stream-json'];
  const streamLine = JSON.stringify({ type: 'user', message: { role: 'user', content: 'hi' } }) + '\n';
  const leanEnv = { QODER_SIMPLE_SYSTEM_PROMPT: '1' };

  // Run independent QC captures in small parallel batches to avoid CPU contention.
  const [sent, aloneSent, teamSent, interactive, streamSent] = await Promise.all([
    sentTools(),
    sentTools({ QODER_ENABLE_AGENT_SESSIONS: '0' }),
    sentTools({ QODER_AGENT_TEAMS: '1' }),
    sentTools({}, planArgs),
    sentTools({}, ['-p', '--input-format', 'stream-json', '-o', 'stream-json'], streamLine),
  ]);
  const [subNone, subBash, subGlobRead, subGrep] = await Promise.all([
    sentTools({}, [...planArgs, '--tools', 'Agent,WebFetch,EnterPlanMode']),
    sentTools({}, [...planArgs, '--tools', 'Bash,Agent,WebFetch,EnterPlanMode']),
    sentTools({}, [...planArgs, '--tools', 'Bash,Glob,WebFetch,Read,Agent,EnterPlanMode']),
    sentTools({}, [...planArgs, '--tools', 'Bash,Grep,WebFetch,Agent,EnterPlanMode']),
  ]);
  const [subReadOnly, subGrepOnly, subReadGrep, subNoFresh, subAloneNone] = await Promise.all([
    sentTools({}, ['--tools', 'Agent,Read']),
    sentTools({}, ['--tools', 'Agent,Grep']),
    sentTools({}, ['--tools', 'Agent,Read,Grep']),
    sentTools({}, ['--disallowed-tools', 'Agent(general-purpose),Agent(Explore),Agent(Plan),Agent(statusline-setup)']),
    sentTools({ QODER_ENABLE_AGENT_SESSIONS: '0' }, ['--tools', 'Agent']),
  ]);
  const [leanSent, leanAloneSent, leanTeamSent, leanSubNone] = await Promise.all([
    sentTools(leanEnv),
    sentTools({ ...leanEnv, QODER_ENABLE_AGENT_SESSIONS: '0' }),
    sentTools({ ...leanEnv, QODER_AGENT_TEAMS: '1' }),
    sentTools(leanEnv, ['--tools', 'Bash,WebFetch,Agent']),
  ]);
  const [leanSubGlob, leanSubGrep, leanYoloNone, leanYoloDefault, workflowOnly] = await Promise.all([
    sentTools(leanEnv, ['--tools', 'Bash,Glob']),
    sentTools(leanEnv, ['--tools', 'Bash,Grep']),
    sentTools(leanEnv, ['--yolo', '--tools', 'Bash']),
    sentTools(leanEnv, ['--yolo']),
    // Without Skill available, QC sends the full authoring reference in Workflow's description.
    sentTools({}, ['--tools', 'Workflow']),
  ]);

  // Import QC's EnterPlanMode helper to cross-check all 16 bitmask combinations.
  const enterPlanMod = await import(join(qcDir, 'packages/core/src/tools/definitions/tool-prompts/enter-plan-mode.ts'));

  // ---- Static adjustments on base tools ----
  const skill = findTool(sent, 'Skill', 'default');
  Object.assign(skill, skillTool(skill));
  const cronCreate = findTool(sent, 'CronCreate', 'default');
  Object.assign(cronCreate, cronCreateTool(cronCreate));
  const scheduleWakeup = findTool(sent, 'ScheduleWakeup', 'default');
  Object.assign(scheduleWakeup, scheduleWakeupTool(scheduleWakeup));
  const monitorPrint = findTool(sent, 'Monitor', 'default');
  Object.assign(monitorPrint, monitorTool(monitorPrint));
  const taskStop = findTool(sent, 'TaskStop', 'default');
  Object.assign(taskStop, taskStopTool(taskStop));
  // Default `Workflow` uses the short description (pointing at `workflow-authoring`);
  // `Workflow full` carries the inline authoring reference when that skill is unavailable.
  const workflowFull = findTool(workflowOnly, 'Workflow', 'workflowOnly');
  sent.push({ ...workflowFull, name: 'Workflow full' });
  const monitorStream = findTool(streamSent, 'Monitor', 'stream');
  sent.push(monitorTool(monitorStream, 'Monitor stream'));
  sent.push(sendMessage(findTool(teamSent, 'SendMessage', 'team')));
  sent.push(enterPlanModeTool(findTool(interactive, 'EnterPlanMode', 'interactive')));
  sent.push(exitPlanModeTool(findTool(interactive, 'ExitPlanMode', 'interactive')));

  // ---- Dynamic metadata: WebFetch (full) ----
  const wfOutputs = [
    findTool(subNone, 'WebFetch', 'subNone').description,
    findTool(subGlobRead, 'WebFetch', 'subGlobRead').description,
    findTool(subGrep, 'WebFetch', 'subGrep').description,
    findTool(sent, 'WebFetch', 'default').description,
  ];
  const wfDynamic: DynamicDesc = {
    slots: [diffSpan(['Read', 'Grep'], wfOutputs, 3, 'WebFetch')],
  };
  // Lean WebFetch must stay static (fail if QC ever makes it depend on Read/Grep).
  assertEqual(
    findTool(leanSubNone, 'WebFetch', 'leanSubNone').description,
    findTool(leanSent, 'WebFetch', 'leanSent').description,
    'WebFetch lean static check',
  );

  // ---- Dynamic metadata: EnterPlanMode ----
  const epTools = ['Glob', 'Grep', 'Read', 'Bash'];
  const epOutputs = Array.from({ length: 1 << epTools.length }, (_, mask) =>
    enterPlanModeTool({
      description: enterPlanMod.getEnterPlanModeDescription(new Set(epTools.filter((_, i) => mask & (1 << i)))),
    }).description,
  );
  // Cross-check generated outputs against real QC requests (with AskUserQuestion wording stripped).
  assertEqual(epOutputs[0], enterPlanModeTool(findTool(subNone, 'EnterPlanMode', 'subNone')).description, 'EnterPlanMode[0]');
  assertEqual(epOutputs[8], enterPlanModeTool(findTool(subBash, 'EnterPlanMode', 'subBash')).description, 'EnterPlanMode[Bash]');
  assertEqual(epOutputs[10], enterPlanModeTool(findTool(subGrep, 'EnterPlanMode', 'subGrep')).description, 'EnterPlanMode[Grep,Bash]');
  assertEqual(epOutputs[13], enterPlanModeTool(findTool(subGlobRead, 'EnterPlanMode', 'subGlobRead')).description, 'EnterPlanMode[Glob,Read,Bash]');
  assertEqual(epOutputs[15], enterPlanModeTool(findTool(interactive, 'EnterPlanMode', 'interactive')).description, 'EnterPlanMode[all]');
  const epDynamic: DynamicDesc = {
    slots: [diffSpan(epTools, epOutputs, 15, 'EnterPlanMode')],
  };

  // ---- Dynamic metadata: Bash (lean + full) ----
  const bashTools = ['Glob', 'Grep'];
  const leanBashReal = [
    findTool(leanSubNone, 'Bash', 'leanSubNone').description,
    findTool(leanSubGlob, 'Bash', 'leanSubGlob').description,
    findTool(leanSubGrep, 'Bash', 'leanSubGrep').description,
    findTool(leanSent, 'Bash', 'leanSent').description,
  ];
  // Lean Bash varies solely in the file-operation command list across Glob/Grep.
  // Extract the full command list (between "to run " and " commands") so every variant is non-empty and self-contained.
  const bashCmdPhrases = leanBashReal.map((desc, mask) => {
    const startMark = 'to run ';
    const endMark = ' commands';
    const s = desc.indexOf(startMark);
    const e = s >= 0 ? desc.indexOf(endMark, s + startMark.length) : -1;
    if (s < 0 || e < 0) throw new Error(`Bash lean[${mask}]: command list markers not found`);
    return desc.slice(s + startMark.length, e);
  });
  const bashCmdSlot: DynamicSlot = {
    tools: bashTools,
    anchor: bashCmdPhrases[3],
    variants: [0, 1, 2, 3],
    phrases: bashCmdPhrases,
  };
  // Lean YOLO strips the file-tool guidance line regardless of Glob/Grep.
  const leanYoloNoneDesc = findTool(leanYoloNone, 'Bash', 'leanYoloNone').description;
  const leanYoloDefaultDesc = findTool(leanYoloDefault, 'Bash', 'leanYoloDefault').description;
  assertEqual(leanYoloNoneDesc, leanYoloDefaultDesc, 'Bash lean YOLO[0] == YOLO[all]');
  const leanFullLines = leanBashReal[3].split('\n');
  const leanYoloLines = leanYoloDefaultDesc.split('\n');
  const removedIdx = leanFullLines.findIndex((l, i) => leanYoloLines[i] !== l);
  if (removedIdx < 0 || leanFullLines.length !== leanYoloLines.length + 1) {
    throw new Error('Bash lean YOLO: expected exactly one removed guidance line');
  }
  const leanYoloStrip = `${leanFullLines[removedIdx]}\n`;
  assertEqual(
    requireReplaceOnce(leanBashReal[3], leanYoloStrip, '', 'Bash lean YOLO line'),
    leanYoloDefaultDesc,
    'Bash lean YOLO line removal',
  );
  const leanBashDynamic: DynamicDesc = {
    yolo_strip: leanYoloStrip,
    slots: [bashCmdSlot],
  };
  for (let mask = 0; mask < 4; mask++) {
    const avail = new Set(bashTools.filter((_, i) => mask & (1 << i)));
    assertEqual(applyDynamic(leanBashReal[3], leanBashDynamic, avail), leanBashReal[mask], `Bash lean[${mask}]`);
  }
  assertEqual(
    applyDynamic(leanBashReal[3], leanBashDynamic, new Set(), true),
    leanYoloNoneDesc,
    'Bash lean YOLO[0]',
  );
  assertEqual(
    applyDynamic(leanBashReal[3], leanBashDynamic, new Set(['Glob', 'Grep']), true),
    leanYoloDefaultDesc,
    'Bash lean YOLO[all]',
  );

  // Full Bash varies in 3 places: commands (same as lean), tool preferences, and find guidance.
  const bashReal = [
    findTool(subBash, 'Bash', 'subBash').description,
    findTool(subGlobRead, 'Bash', 'subGlobRead').description,
    findTool(subGrep, 'Bash', 'subGrep').description,
    findTool(sent, 'Bash', 'default').description,
  ];
  // Normalize the command list out of all 4 real descriptions so only preferences + find guidance remain.
  const bashNorm = bashReal.map((desc, mask) => {
    const cur = bashCmdSlot.phrases[bashCmdSlot.variants[mask]];
    return cur === bashCmdSlot.anchor ? desc : requireReplaceOnce(desc, cur, bashCmdSlot.anchor, `Bash norm[${mask}]`);
  });
  // Masks 3 vs 1 (both have Glob) differ ONLY by the single Grep preference line between Glob and Read preferences.
  const lines1 = bashNorm[1].split('\n');
  const lines3 = bashNorm[3].split('\n');
  const grepIdx = lines3.findIndex((l, i) => lines1[i] !== l);
  if (grepIdx <= 0 || grepIdx + 1 >= lines3.length) throw new Error('Bash: Grep preference line not found between masks 1 and 3');
  const globPrefLine = lines3[grepIdx - 1];
  const grepPrefLine = lines3[grepIdx];
  const readPrefLine = lines3[grepIdx + 1];
  if (lines1[grepIdx - 1] !== globPrefLine || lines1[grepIdx] !== readPrefLine) {
    throw new Error('Bash: unexpected line layout around Glob/Grep/Read preferences');
  }
  const bashPrefPhrases = [
    readPrefLine,
    `${globPrefLine}\n${readPrefLine}`,
    `${grepPrefLine}\n${readPrefLine}`,
    `${globPrefLine}\n${grepPrefLine}\n${readPrefLine}`,
  ];
  const bashPrefSlot: DynamicSlot = {
    tools: bashTools,
    anchor: bashPrefPhrases[3],
    variants: [0, 1, 2, 3],
    phrases: bashPrefPhrases,
  };
  // Normalize preferences out of masks 0 and 1 so ONLY the find guidance differs.
  const bashNoFindPref = [
    requireReplaceOnce(bashNorm[0], bashPrefPhrases[0], bashPrefSlot.anchor, 'Bash pref norm[0]'),
    requireReplaceOnce(bashNorm[1], bashPrefPhrases[1], bashPrefSlot.anchor, 'Bash pref norm[1]'),
  ];
  const rawFindSlot = diffSpan(['Glob'], bashNoFindPref, 0, 'Bash find guidance');
  if (rawFindSlot.phrases[rawFindSlot.variants[1]] !== '') {
    throw new Error('Bash: expected pure removal of find guidance when Glob is present');
  }
  const findGuidance = rawFindSlot.anchor;
  const findIdx = bashNoFindPref[0].indexOf(findGuidance);
  let anchorEnd = findIdx;
  while (anchorEnd > 0 && bashNoFindPref[0][anchorEnd - 1] === '\n') anchorEnd--;
  const prevNl = bashNoFindPref[0].lastIndexOf('\n', anchorEnd - 1);
  const findAnchor = bashNoFindPref[0].slice(prevNl + 1, findIdx);
  if (!findAnchor) throw new Error('Bash: empty anchor before find guidance');
  const bashFindSlot: DynamicSlot = {
    tools: ['Glob'],
    anchor: findAnchor,
    variants: [0, 1],
    phrases: [findAnchor + findGuidance, findAnchor],
  };
  const bashDynamic: DynamicDesc = {
    slots: [bashCmdSlot, bashPrefSlot, bashFindSlot],
  };
  for (let mask = 0; mask < 4; mask++) {
    const avail = new Set(bashTools.filter((_, i) => mask & (1 << i)));
    assertEqual(applyDynamic(bashReal[3], bashDynamic, avail), bashReal[mask], `Bash[${mask}]`);
  }

  // ---- Dynamic metadata: Agent (full & without sessions) ----
  const agentDefault = dropUnsupported(findTool(sent, 'Agent', 'default').description);
  const agentNone = dropUnsupported(findTool(subNone, 'Agent', 'subNone').description);
  const agentRead = dropUnsupported(findTool(subReadOnly, 'Agent', 'subReadOnly').description);
  const agentGrep = dropUnsupported(findTool(subGrepOnly, 'Agent', 'subGrepOnly').description);
  const agentReadGrep = dropUnsupported(findTool(subReadGrep, 'Agent', 'subReadGrep').description);
  const agentBash = dropUnsupported(findTool(subBash, 'Agent', 'subBash').description);
  const agentReadBash = dropUnsupported(findTool(subGlobRead, 'Agent', 'subGlobRead').description);
  const agentGrepBash = dropUnsupported(findTool(subGrep, 'Agent', 'subGrep').description);
  const agentEmpty = dropUnsupported(findTool(subNoFresh, 'Agent', 'subNoFresh').description);
  if (agentEmpty.includes('Usage notes:') || !agentDefault.startsWith(agentEmpty)) {
    throw new Error('Agent empty: expected base intro description without Usage notes');
  }
  // Grep supersedes Bash in QC's "## When not to use".
  assertEqual(agentGrepBash, agentGrep, 'Agent[Grep,Bash] == Agent[Grep]');
  assertEqual(agentReadGrep, agentDefault, 'Agent[Read,Grep] == Agent[default]');

  const agentWhenSlot = diffSpan(
    ['Read', 'Grep', 'Bash'],
    [agentNone, agentRead, agentGrep, agentReadGrep, agentBash, agentReadBash, agentGrepBash, agentDefault],
    7,
    'Agent When-not-to-use',
  );
  // SendMessage slot: zoder identifies agents by agentId (not name).
  const agentWithMsg = requireReplaceOnce(
    dropUnsupported(findTool(teamSent, 'Agent', 'team').description),
    "with the agent's ID or name;",
    "with the agent's ID;",
    'Agent SendMessage wording',
  );
  const agentMsgSlot = diffSpan(['SendMessage'], [agentDefault, agentWithMsg], 0, 'Agent SendMessage');
  const agentDynamic: DynamicDesc = {
    empty: agentEmpty,
    slots: [agentWhenSlot, agentMsgSlot],
  };

  // Agent without sessions shares the same When-not-to-use & empty base; verify against QC.
  const aloneAgent = findTool(aloneSent, 'Agent', 'alone');
  const aloneDefault = dropUnsupported(aloneAgent.description);
  const aloneNone = dropUnsupported(findTool(subAloneNone, 'Agent', 'subAloneNone').description);
  const agentAloneDynamic: DynamicDesc = {
    empty: agentEmpty,
    slots: [agentWhenSlot],
  };
  assertEqual(applyDynamic(aloneDefault, agentAloneDynamic, new Set()), aloneNone, 'Agent without sessions[0]');
  sent.push({ ...aloneAgent, name: 'Agent without sessions' });

  // ---- Dynamic metadata: Agent (lean & lean without sessions) ----
  const leanAgentTool = findTool(leanSent, 'Agent', 'leanSent');
  const leanAgentDefault = dropUnsupported(leanAgentTool.description);
  const leanAgentNone = dropUnsupported(findTool(leanSubNone, 'Agent', 'leanSubNone').description);
  // Lean Agent has no "## When not to use"; fail if QC ever makes it depend on Read/Grep/Bash.
  assertEqual(leanAgentNone, leanAgentDefault, 'Agent lean static When-not-to-use check');
  const leanAgentWithMsg = requireReplaceOnce(
    dropUnsupported(findTool(leanTeamSent, 'Agent', 'leanTeam').description),
    "with the agent's ID or name to continue",
    "with the agent's ID to continue",
    'Agent lean SendMessage wording',
  );
  const leanAgentMsgSlot = diffSpan(['SendMessage'], [leanAgentDefault, leanAgentWithMsg], 0, 'Agent lean SendMessage');
  const leanAgentDynamic: DynamicDesc = {
    empty: agentEmpty,
    slots: [leanAgentMsgSlot],
  };
  const leanAgentAloneDynamic: DynamicDesc = {
    empty: agentEmpty,
    slots: [],
  };

  // Add the 8 lean tool definitions (+ Agent lean without sessions).
  const leanTools = ['Agent', 'Bash', 'Edit', 'Glob', 'Grep', 'Read', 'WebFetch', 'Write'];
  for (const name of leanTools) {
    const t = findTool(leanSent, name, 'leanSent');
    sent.push({ ...t, name: `${name} lean` });
  }
  const leanAloneAgent = findTool(leanAloneSent, 'Agent', 'leanAlone');
  sent.push({ ...leanAloneAgent, name: 'Agent lean without sessions' });

  const dynamicByName: Record<string, DynamicDesc> = {
    Agent: agentDynamic,
    'Agent without sessions': agentAloneDynamic,
    'Agent lean': leanAgentDynamic,
    'Agent lean without sessions': leanAgentAloneDynamic,
    Bash: bashDynamic,
    'Bash lean': leanBashDynamic,
    EnterPlanMode: epDynamic,
    WebFetch: wfDynamic,
  };

  const names = [
    'Agent',
    'Agent lean',
    'Agent lean without sessions',
    'Agent without sessions',
    'Bash',
    'Bash lean',
    'CreateGoal',
    'CronCreate',
    'CronDelete',
    'CronList',
    'Edit',
    'Edit lean',
    'EnterPlanMode',
    'EnterWorktree',
    'ExitPlanMode',
    'ExitWorktree',
    'GetGoal',
    'Glob',
    'Glob lean',
    'Grep',
    'Grep lean',
    'Monitor',
    'Monitor stream',
    'NotebookEdit',
    'Read',
    'Read lean',
    'ScheduleWakeup',
    'SendMessage',
    'Skill',
    'TaskCreate',
    'TaskGet',
    'TaskList',
    'TaskStop',
    'TaskUpdate',
    'UpdateGoal',
    'WebFetch',
    'WebFetch lean',
    'Workflow',
    'Workflow full',
    'Write',
    'Write lean',
  ];
  const out = names.map((name) => {
    const t = findTool(sent, name, 'output');
    const description = dropUnsupported(t.description);
    const dynamic = dynamicByName[name];
    return dynamic ? { name, description, input_schema: t.parameters, dynamic } : { name, description, input_schema: t.parameters };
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

/** Non-transitional UTS #46 mapping, ignored, disallowed, and validity tables for IDNA ToASCII. */
function unicodeIdna() {
  // Probe ladder so RTL letters, AN digits, ZWNJ, and ZWJ are not misclassified
  // as disallowed by Bidi or CONTEXTJ rules on a single `q<ch>q` wrapper.
  const contexts: [string, string][] = [
    ['q', 'q'],
    ['\u05d0', '\u05d0'],
    ['\u0628', '\u0628'],
    ['\u0915\u094d', '\u0915'],
  ];

  const single: [number, number][] = [];
  const multi: [number, number, number][] = [];
  const multiPool: number[] = [];
  const ignored: number[] = [];
  const disallowed: [number, number][] = [];
  const validNfc: number[] = [];
  let disStart = -1;

  for (let cp = 0x80; cp <= 0x10ffff; cp++) {
    if (cp >= 0xd800 && cp <= 0xdfff) {
      if (disStart === -1) disStart = cp;
      continue;
    }
    const ch = String.fromCodePoint(cp);
    let ascii = '';
    let pre = '';
    let suf = '';
    for (const [p, s] of contexts) {
      const candidate = domainToASCII(`${p}${ch}${s}`);
      if (candidate) {
        ascii = candidate;
        pre = p;
        suf = s;
        break;
      }
    }
    if (!ascii) {
      if (disStart === -1) disStart = cp;
      continue;
    }
    if (disStart !== -1) {
      disallowed.push([disStart, cp - 1]);
      disStart = -1;
    }
    const uni = ascii.includes('xn--') ? domainToUnicode(ascii) : ascii;
    if (!uni.startsWith(pre) || !uni.endsWith(suf)) {
      throw new Error(`unexpected UTS #46 probe mismatch for U+${cp.toString(16)}: ${ascii} -> ${uni}`);
    }
    const inner = uni.slice(pre.length, uni.length - suf.length);
    if (inner === '') {
      ignored.push(cp);
      continue;
    }
    const nfcCh = ch.normalize('NFC');
    if (inner === nfcCh) {
      if (nfcCh === ch) validNfc.push(cp);
      continue;
    }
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

  // Validity tables for UTS #46 leading combining mark, RFC 5892 CONTEXTJ
  // (Virama + Joining_Type), and RFC 5893 CheckBidi (non-L classes).
  const markRe = /^\p{M}$/u;
  const marks: number[] = [];
  const viramas: number[] = [];
  const joining: [number, string][] = [];
  const bidi: [number, string][] = [];

  for (const cp of validNfc) {
    const ch = String.fromCodePoint(cp);
    if (markRe.test(ch)) marks.push(cp);

    const isVirama = Boolean(domainToASCII(`q${ch}\u200dq`) || domainToASCII(`\u05d0${ch}\u200d\u05d0`));
    if (isVirama) viramas.push(cp);

    if (cp !== 0x200c && cp !== 0x200d) {
      const canRight = Boolean(domainToASCII(`\u0628\u200c${ch}`) || domainToASCII(`\u1820\u200c${ch}`));
      const canLeft =
        !isVirama &&
        Boolean(
          domainToASCII(`${ch}\u200c\u0628`) ||
            domainToASCII(`\u05d0${ch}\u200c\u0628`) ||
            domainToASCII(`${ch}\u200c\u1820`) ||
            domainToASCII(`q${ch}\u200c\u1820`),
        );
      if (canLeft && canRight) joining.push([cp, 'D']);
      else if (canLeft) joining.push([cp, 'L']);
      else if (canRight) joining.push([cp, 'R']);
      else if (domainToASCII(`\u0628\u200c${ch}\u0628`) || domainToASCII(`\u1820\u200c${ch}\u1820`)) {
        joining.push([cp, 'T']);
      }
    }

    if (cp === 0x200c || cp === 0x200d) {
      bidi.push([cp, 'other']);
      continue;
    }
    const ltrMid = Boolean(domainToASCII(`q${ch}q.\u05d0`));
    const rtlMid = Boolean(domainToASCII(`\u05d0${ch}\u05d0`));
    if (!ltrMid && !rtlMid) {
      bidi.push([cp, 'forbidden']);
    } else if (!ltrMid && rtlMid) {
      if (domainToASCII(`${ch}\u05d0`)) bidi.push([cp, 'r_al']);
      else if (!domainToASCII(`\u05d0${ch}1`)) bidi.push([cp, 'an']);
      else throw new Error(`unexpected Bidi class for U+${cp.toString(16)}`);
    } else if (ltrMid && !rtlMid) {
      // Default class `.l`, omitted from table for compactness.
    } else {
      if (!domainToASCII(`\u05d0${ch}\u0660`)) bidi.push([cp, 'en']);
      else if (domainToASCII(`q${ch}.\u05d0`)) bidi.push([cp, 'nsm']);
      else bidi.push([cp, 'other']);
    }
  }

  const singleRuns: [number, number, number][] = [];
  for (const [cp, dst] of single) {
    const delta = dst - cp;
    const last = singleRuns[singleRuns.length - 1];
    if (last && last[0] + last[1] === cp && last[2] === delta && last[1] < 255) last[1]++;
    else singleRuns.push([cp, 1, delta]);
  }

  const toRanges = (list: number[]): [number, number][] => {
    const out: [number, number][] = [];
    for (const cp of list) {
      const last = out[out.length - 1];
      if (last && last[1] + 1 === cp) last[1] = cp;
      else out.push([cp, cp]);
    }
    return out;
  };
  const toTaggedRanges = (list: [number, string][]): [number, number, string][] => {
    const out: [number, number, string][] = [];
    for (const [cp, tag] of list) {
      const last = out[out.length - 1];
      if (last && last[1] + 1 === cp && last[2] === tag) last[1] = cp;
      else out.push([cp, cp, tag]);
    }
    return out;
  };

  const ignoredRuns = toRanges(ignored);
  const markRuns = toRanges(marks);
  const viramaRuns = toRanges(viramas);
  const joiningRuns = toTaggedRanges(joining);
  const bidiRuns = toTaggedRanges(bidi);

  const emitRanges = (name: string, runs: [number, number][]) => {
    let out = `\npub const ${name} = [_]Range{\n`;
    for (let i = 0; i < runs.length; i += 5) {
      out += `    ${runs.slice(i, i + 5).map(([s, e]) => `.{ .start = 0x${s.toString(16)}, .end = 0x${e.toString(16)} }`).join(', ')},\n`;
    }
    return `${out}};\n`;
  };

  let text = '//! UTS #46 non-transitional IDNA tables, generated by `tests/parity/generate.ts`.\n\n';
  text += 'pub const SingleRun = struct { start: u24, len: u8, delta: i24 };\n';
  text += 'pub const MultiMap = struct { cp: u24, off: u16, len: u8 };\n';
  text += 'pub const Range = struct { start: u24, end: u24 };\n';
  text += 'pub const JoinType = enum(u8) { U, L, D, R, T };\n';
  text += 'pub const JoinRange = struct { start: u24, end: u24, kind: JoinType };\n';
  text += 'pub const BidiClass = enum(u8) { l, r_al, an, en, nsm, other, forbidden };\n';
  text += 'pub const BidiRange = struct { start: u24, end: u24, class: BidiClass };\n';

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

  text += emitRanges('ignored_ranges', ignoredRuns);
  text += emitRanges('disallowed_ranges', disallowed);
  text += emitRanges('mark_ranges', markRuns);
  text += emitRanges('virama_ranges', viramaRuns);

  text += '\npub const joining_ranges = [_]JoinRange{\n';
  for (let i = 0; i < joiningRuns.length; i += 4) {
    text += `    ${joiningRuns.slice(i, i + 4).map(([s, e, k]) => `.{ .start = 0x${s.toString(16)}, .end = 0x${e.toString(16)}, .kind = .${k} }`).join(', ')},\n`;
  }
  text += '};\n';

  text += '\npub const bidi_ranges = [_]BidiRange{\n';
  for (let i = 0; i < bidiRuns.length; i += 4) {
    text += `    ${bidiRuns.slice(i, i + 4).map(([s, e, c]) => `.{ .start = 0x${s.toString(16)}, .end = 0x${e.toString(16)}, .class = .${c} }`).join(', ')},\n`;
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

// ---- built-in workflows & authoring reference ---------------------------------

async function builtinWorkflows() {
  const builtins = await import(join(qcDir, 'packages/core/src/workflows/workflow-builtins.ts'));
  const prompts = await import(join(qcDir, 'packages/core/src/workflows/workflow-prompts.ts'));
  const prevModel = process.env.QODER_SUBAGENT_MODEL;
  delete process.env.QODER_SUBAGENT_MODEL;
  try {
    const script: string = builtins.DEEP_RESEARCH_WORKFLOW_SCRIPT;
    if (!script || !script.includes('name: "deep-research"')) {
      throw new Error('builtinWorkflows: unexpected DEEP_RESEARCH_WORKFLOW_SCRIPT');
    }
    const authoringRef: string = prompts.getWorkflowAuthoringReference();
    if (!authoringRef || !authoringRef.startsWith('# Workflow authoring reference')) {
      throw new Error('builtinWorkflows: unexpected workflow authoring reference');
    }
    save('workflow/builtin/deep-research.js', script);
    save('workflow/builtin/authoring-reference.md', authoringRef);
  } finally {
    if (prevModel !== undefined) process.env.QODER_SUBAGENT_MODEL = prevModel;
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
    if (d.name === 'Explore' && !d.descriptionLean) {
      throw new Error('builtinAgents: expected Explore agent to define descriptionLean');
    }
    return {
      name: d.name,
      description: d.description,
      ...(d.descriptionLean ? { description_lean: d.descriptionLean } : {}),
      variants,
      prompts,
    };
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

for (const dir of ['config', 'tools/search', 'permission/shell', 'skills/builtin', 'workflow/builtin']) mkdirSync(join(src, dir), { recursive: true });
const parts = { fileTypes, unicodeRanges, unicodeNfc, unicodeIdna, tools, readOnlyFlags, compactPrompt, builtinSkills, builtinWorkflows, builtinAgents, settingsSchema };
for (const [name, make] of Object.entries(parts)) if (process.argv.length < 3 || process.argv.includes(name)) await make();
process.exit(0);

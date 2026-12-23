// Kills qodercli-zig at random moments and checks what a later --resume sees:
//
//   bun tests/crash/kill9.ts <qodercli-zig binary> [rounds]
//
// A command that was started before the kill must never run a second time, the
// conversation must stay a single chain, and every call must have one result.
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { chat, type Reply } from '../parity/sse.ts';
import { startMock } from '../parity/mock.ts';

const CONCURRENCY = 6;
const binary = resolve(process.argv[2] ?? '');
const rounds = Number(process.argv[3] ?? 200);
const mock = startMock();
const root = realpathSync(mkdtempSync(join(tmpdir(), 'qz-crash-')));
const problems: string[] = [];

const end = (reason: string, tokens: number) => chat.end(reason).replace('"prompt_tokens":10', `"prompt_tokens":${tokens}`);
const call = (n: number, name: string, input: object, tokens = 10): Reply => ({ body: chat.text(`step ${n}`) + chat.tool(0, `c${n}`, name, JSON.stringify(input)) + end('tool_calls', tokens) });
const say = (text: string): Reply => ({ body: chat.text(text) + chat.end() });

interface Dirs { key: string; ws: string; home: string; id: string }

function setup(key: string, replies: Reply[]): Dirs {
  const ws = join(root, key, 'ws');
  const home = join(root, key, 'home');
  mkdirSync(ws, { recursive: true });
  mkdirSync(join(home, '.qoder'), { recursive: true });
  mock.register(key, replies);
  const providers = { p: { baseUrl: `http://127.0.0.1:${mock.port}/${key}`, apiKey: 'k', models: [{ model: 'm', contextWindow: 60_000, maxOutputTokens: 4_000 }] } };
  writeFileSync(join(home, '.qoder/settings.json'), JSON.stringify({ providers }));
  return { key, ws, home, id: crypto.randomUUID() };
}

const start = (d: Dirs, ...args: string[]) =>
  Bun.spawn([binary, '-p', '-m', 'p/m', '--yolo', '--output-format', 'stream-json', ...args], {
    cwd: d.ws,
    env: { PATH: process.env.PATH!, HOME: d.home, SHELL: '/bin/bash' },
    stdin: 'ignore',
    stdout: 'pipe',
    stderr: 'pipe',
  });

const projectDir = (d: Dirs) => join(d.home, '.qodercli-zig/projects', d.ws.replace(/[^A-Za-z0-9]/g, '-'));
const transcript = (d: Dirs) => join(projectDir(d), `${d.id}.jsonl`);

/** Every message of a request that has a call must be followed by its result. */
function checkPairs(messages: any[], where: string) {
  const open = new Set<string>();
  const seen = new Set<string>();
  for (const m of messages) {
    if (m.role === 'tool') {
      if (!open.delete(m.tool_call_id)) problems.push(`${where}: result ${m.tool_call_id} without a call`);
      continue;
    }
    if (open.size > 0) problems.push(`${where}: calls ${[...open]} have no result`);
    open.clear();
    for (const t of m.tool_calls ?? []) {
      if (seen.has(t.id)) problems.push(`${where}: call ${t.id} appears twice`);
      seen.add(t.id);
      open.add(t.id);
    }
  }
  if (open.size > 0) problems.push(`${where}: calls ${[...open]} have no result`);
}

let resumed = 0;
let early = 0;
let interrupted = 0;
let compacted = 0;

/** A command outlives the kill, and on a busy machine its shell may not even
 * have started yet: waits until no process mentions one of `words`. */
async function commandsEnded(words: string[], where: string) {
  for (let i = 0; i < 200; i++) {
    const ps = Bun.spawn(['ps', '-axww', '-o', 'command'], { stdout: 'pipe' });
    const list = await new Response(ps.stdout).text();
    if (!words.some((w) => list.includes(w))) return;
    await Bun.sleep(25);
  }
  problems.push(`${where}: a command is still running long after the kill`);
}

/** Runs a script of appending commands, kills it, and resumes. */
async function killOnce(n: number) {
  const steps = 6;
  // Every second round compacts in the middle.
  const compact = n % 2 === 1;
  const replies: Reply[] = [];
  const marker = `crash-${crypto.randomUUID()}`;
  for (let i = 0; i < steps; i++) {
    replies.push(call(i, 'Bash', { command: `echo ${i} >> ran.txt; sleep 0.02 # ${marker}` }, compact && i === 3 ? 50_000 : 10));
    if (compact && i === 3) replies.push(say('<summary>so far</summary>'));
  }
  replies.push(say('finished'));
  const d = setup(`k${n}`, replies);
  const child = start(d, 'go', '--session-id', d.id);
  // The whole script takes about 400 ms.
  await Bun.sleep(Math.random() * 450);
  child.kill('SIGKILL');
  await child.exited;
  await commandsEnded([marker, d.id], d.key);
  const before = existsSync(join(d.ws, 'ran.txt')) ? readFileSync(join(d.ws, 'ran.txt'), 'utf8') : '';
  const lines = before.split('\n').filter(Boolean);
  if (new Set(lines).size !== lines.length) problems.push(`${d.key}: a command ran twice before the kill`);
  if (!existsSync(transcript(d))) {
    // Nothing was sent to the model yet, or it was not durable.
    if (mock.requests(d.key).length > 0) problems.push(`${d.key}: the model was asked before the prompt was saved`);
    early++;
    return;
  }

  mock.register(d.key, [say('again')]);
  const again = start(d, 'continue please', '--resume', d.id);
  const [out, err] = await Promise.all([new Response(again.stdout).text(), new Response(again.stderr).text()]);
  await again.exited;
  if (again.exitCode !== 0) {
    // Records without a message are not a session yet.
    if (mock.requests(d.key).length === 0 && !readFileSync(transcript(d), 'utf8').includes('"type":"user"')) return void early++;
    problems.push(`${d.key}: resume exits with ${again.exitCode}: ${err.slice(0, 300)} ${out.slice(-300)}`);
    return;
  }
  resumed++;
  const messages = mock.requests(d.key)[0].body.messages;
  checkPairs(messages, d.key);
  const text = JSON.stringify(messages);
  if (text.includes('stream truncated')) interrupted++;
  if (text.includes('This session is being continued')) compacted++;
  else for (const i of lines) if (!text.includes(`"c${i}"`)) problems.push(`${d.key}: command ${i} ran but the conversation does not know it`);
  if (!text.includes('continue please')) problems.push(`${d.key}: the new prompt is missing`);
  const after = readFileSync(join(d.ws, 'ran.txt'), { encoding: 'utf8', flag: 'a+' });
  if (after !== before) problems.push(`${d.key}: resuming ran a command again`);
  checkChain(d);
}

/** Following parents from the last leaf must end at a start, without gaps. */
function checkChain(d: Dirs) {
  const records = readFileSync(transcript(d), 'utf8').split('\n').filter(Boolean).flatMap((l) => {
    try {
      return [JSON.parse(l)];
    } catch {
      return [];
    }
  });
  const parents = new Map(records.filter((r) => r.uuid).map((r) => [r.uuid, r.parentUuid]));
  let at = records.filter((r) => r.type === 'active-leaf').at(-1)?.leafUuid;
  for (let steps = 0; at; steps++) {
    if (!parents.has(at) || steps > parents.size) return void problems.push(`${d.key}: the chain is broken at ${at}`);
    at = parents.get(at);
  }
}

/** Cuts the file at every byte of its last line. */
async function truncateTail() {
  const d = setup('cut', [call(0, 'Bash', { command: 'echo x' }), say('done')]);
  await start(d, 'go', '--session-id', d.id).exited;
  const whole = readFileSync(transcript(d));
  const last = whole.lastIndexOf(10, whole.length - 2) + 1;
  const cuts = Array.from({ length: whole.length - last }, (_, i) => last + i);
  mock.register(d.key, [say('again')]);
  await each(cuts, async (at) => {
    const copy = { ...d, id: crypto.randomUUID() };
    writeFileSync(transcript(copy), whole.subarray(0, at).toString().replaceAll(d.id, copy.id));
    const child = start(copy, 'more', '--resume', copy.id);
    await child.exited;
    if (child.exitCode !== 0) problems.push(`cut at ${at - last}: exit ${child.exitCode}: ${await new Response(child.stderr).text()}`);
    for (const line of readFileSync(transcript(copy), 'utf8').split('\n').slice(0, -1)) {
      if (line.length === at - last) continue; // the damaged line itself stays
      JSON.parse(line);
    }
  });
  return cuts.length;
}

/** Two processes must not write the same session. */
async function twoProcesses() {
  const d = setup('two', [say('one')]);
  await start(d, 'go', '--session-id', d.id).exited;
  mock.register(d.key, [{ body: chat.text('busy'), hang: true }]);
  const first = start(d, 'long', '--resume', d.id);
  while (mock.requests(d.key).length === 0) await Bun.sleep(10);
  const before = readFileSync(transcript(d), 'utf8');
  const second = start(d, 'other', '--resume', d.id);
  const err = await new Response(second.stderr).text();
  await second.exited;
  if (second.exitCode !== 42 || !err.includes('is in use by another')) problems.push(`two processes: exit ${second.exitCode}: ${err}`);
  if (readFileSync(transcript(d), 'utf8') !== before) problems.push('two processes: the second one changed the file');
  first.kill('SIGTERM');
  await first.exited;
}

/** Everything a session started must end with it. */
async function noProcessLeft() {
  const d = setup('left', [
    call(0, 'Bash', { command: 'sleep 97 & sleep 0.05' }),
    call(1, 'Bash', { command: 'sleep 98; echo no', run_in_background: true }),
    { body: chat.tool(0, 'c2', 'Bash', JSON.stringify({ command: "sh -c 'sleep 96 & sleep 96'" })) + chat.end('tool_calls') },
  ]);
  const child = start(d, 'go');
  while (mock.requests(d.key).length < 3) await Bun.sleep(10);
  await Bun.sleep(300);
  child.kill('SIGINT');
  const at = Date.now();
  await child.exited;
  if (child.exitCode !== 130) problems.push(`interrupt: exit ${child.exitCode}`);
  if (Date.now() - at > 4000) problems.push(`interrupt: took ${Date.now() - at} ms`);
  await Bun.sleep(100);
  const list = Bun.spawnSync(['ps', '-axo', 'command']).stdout.toString();
  for (const s of ['sleep 96', 'sleep 97', 'sleep 98']) if (list.split('\n').includes(s)) problems.push(`interrupt: "${s}" is still running`);
}

/** Every background command is reported once. */
async function manyTasks() {
  const count = 50;
  const calls = Array.from({ length: count }, (_, i) => chat.tool(i, `b${i}`, 'Bash', JSON.stringify({ command: 'sleep 0.5', run_in_background: true, description: `task ${i}` }))).join('');
  const d = setup('many', [{ body: calls + chat.end('tool_calls') }, say('waiting')]);
  const child = start(d, 'go');
  const out = await new Response(child.stdout).text();
  await child.exited;
  const seen = new Map<string, number>();
  for (const line of out.split('\n').filter(Boolean)) {
    const f = JSON.parse(line);
    if (f.type !== 'user' || !f.isSynthetic) continue;
    for (const m of JSON.stringify(f).matchAll(/Background command \\+"(task \d+)\\+" completed/g)) seen.set(m[1], (seen.get(m[1]) ?? 0) + 1);
  }
  if (seen.size !== count || [...seen.values()].some((n) => n !== 1)) problems.push(`many tasks: ${seen.size} of ${count} reported, ${[...seen.values()].filter((n) => n > 1).length} more than once`);
}

/** An agent that a killed process ran goes on by the id of its task. */
async function resumeAgent(n: number) {
  const marker = `crash-${crypto.randomUUID()}`;
  const steps = 3;
  const work = (more: Reply[]) => ({ work: [...Array.from({ length: steps }, (_, i) => call(100 + i, 'Bash', { command: `echo ${i} >> ran.txt; sleep 0.05 # ${marker}` })), ...more] });
  const d = setup(`agent${n}`, []);
  mock.register(d.key, [call(0, 'Agent', { description: 'Work', prompt: 'work' }), say('waiting')], work([say('done')]));
  const child = start(d, 'go', '--session-id', d.id);
  const agents = join(projectDir(d), d.id, 'subagents');
  while (!existsSync(join(d.ws, 'ran.txt')) && child.exitCode === null) await Bun.sleep(5);
  await Bun.sleep(n * 40);
  child.kill('SIGKILL');
  await child.exited;
  await commandsEnded([marker, d.id], d.key);
  const before = readFileSync(join(d.ws, 'ran.txt'), 'utf8');
  const task = readdirSync(agents).find((f) => f.startsWith('task-'))!.slice('task-'.length, -'.json'.length);
  mock.register(d.key, [call(1, 'SendMessage', { to: task, summary: 'more', message: 'go on please' }), say('sent'), say('heard')], { work: [say('again')] });
  const second = Bun.spawn([binary, '-p', 'more', '-m', 'p/m', '--yolo', '--output-format', 'stream-json', '--resume', d.id], {
    cwd: d.ws, env: { PATH: process.env.PATH!, HOME: d.home, SHELL: '/bin/bash', QODER_AGENT_TEAMS: '1' }, stdin: 'ignore', stdout: 'pipe', stderr: 'pipe',
  });
  const out = await new Response(second.stdout).text();
  await second.exited;
  if (second.exitCode !== 0 || !/was stopped \((failed|completed)\); resumed it/.test(out) || !out.includes('<result>again</result>')) return void problems.push(`${d.key}: not resumed: ${out.slice(-600)}`);
  const asked = mock.requests(d.key).filter((r) => r.route === 'work');
  if (asked.length !== 1) return void problems.push(`${d.key}: ${asked.length} requests of the agent`);
  checkPairs(asked[0].body.messages, d.key);
  if (!JSON.stringify(asked[0].body.messages).includes('go on please')) problems.push(`${d.key}: the message is missing`);
  if (readFileSync(join(d.ws, 'ran.txt'), 'utf8') !== before) problems.push(`${d.key}: a command ran again`);
  const files = readdirSync(agents).filter((f) => f.endsWith('.jsonl'));
  const roots = files.length === 1 ? readFileSync(join(agents, files[0]), 'utf8').split('"parentUuid":null').length - 1 : 0;
  if (roots !== 1) problems.push(`${d.key}: ${files.length} conversations, ${roots} roots`);
}

/** A task that is far longer than the context window still ends. */
async function smallWindow() {
  const steps = 40;
  // Every sixth prompt is over the threshold of 21000, and all fit the window.
  const replies = Array.from({ length: steps }, (_, i) => call(i, 'Bash', { command: `echo ${i} >> ran.txt` }, 10 + (i % 6) * 4_400));
  const d = setup('small', [...replies, say('finished')]);
  const child = start(d, 'go', '--context-window', '32000');
  const out = await new Response(child.stdout).text();
  await child.exited;
  const boundaries = out.split('"compact_boundary"').length - 1;
  const sent = mock.requests(d.key).length;
  if (child.exitCode !== 0 || !out.includes('finished')) problems.push(`small window: exit ${child.exitCode}: ${out.slice(-300)}`);
  if (boundaries < 2 || sent !== steps + 1) problems.push(`small window: ${boundaries} compactions, ${sent} requests`);
  const ran = readFileSync(join(d.ws, 'ran.txt'), 'utf8').split('\n').length - 1;
  if (ran < 30) problems.push(`small window: only ${ran} commands`);
}

async function each<T>(list: T[], f: (x: T) => Promise<void>) {
  const queue = [...list];
  await Promise.all(Array.from({ length: CONCURRENCY }, async () => {
    for (let x = queue.shift(); x !== undefined; x = queue.shift()) await f(x);
  }));
}

const started = Date.now();
await each(Array.from({ length: rounds }, (_, i) => i), (i) => killOnce(i).catch((e) => void problems.push(`k${i}: ${e}`)));
const cuts = await truncateTail();
await Promise.all([twoProcesses(), noProcessLeft(), manyTasks(), smallWindow(), ...[0, 1, 2, 3].map((n) => resumeAgent(n).catch((e) => void problems.push(`agent${n}: ${e}`)))]);
mock.stop();
if (problems.length === 0) rmSync(root, { recursive: true, force: true });
else appendFileSync(join(root, 'problems.txt'), problems.join('\n'));
for (const p of problems.slice(0, 30)) console.log(p);
console.log(`${rounds} kills: ${resumed} resumed (${interrupted} with an interrupted call, ${compacted} compacted), ${early} before anything was saved; ${cuts} cuts; ${problems.length} problems (${Math.round((Date.now() - started) / 1000)}s)`);
if (problems.length > 0) console.log(`files: ${readdirSync(root).length} in ${root}`);
process.exit(problems.length === 0 ? 0 : 1);

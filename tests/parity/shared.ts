// QC (from source) and zoder with one configuration directory: each must be
// able to go on with what the other left there, also at the same time.
//
//   bun tests/parity/shared.ts <zoder binary>
//
// QC is the one of qc.ts, which is only read.
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { startMock } from './mock.ts';
import { qcCheckout } from './qc.ts';
import { chat, messages, type Reply } from './sse.ts';

const binary = resolve(process.argv[2] ?? '');
const brand = { BRAND_NAME: 'Qoder', BRAND_USER_CONFIG_DIR_NAME: '.qoder', BRAND_PROJECT_CONFIG_DIR_NAME: '.qoder', BRAND_ENV_PREFIX: 'QODER_', BRAND_FIXED_ENV_PREFIX: 'QODER_' };
if (!process.env.QZ_SHARED_ROOT) {
  // Modules of QC run in this process, and Bun looks up the home directory only
  // once. So everything happens in a second process that never knew another.
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'qz-shared-')));
  const env: Record<string, string | undefined> = { ...process.env };
  for (const name of Object.keys(env)) if (/^(QODER|ZODER)/.test(name)) delete env[name];
  const home = join(root, 'home');
  mkdirSync(home);
  const child = Bun.spawnSync([process.execPath, import.meta.path, binary], {
    env: { ...env, ...brand, HOME: home, QODER_CONFIG_DIR: join(home, '.qoder'), QZ_SHARED_ROOT: root, QC_DIR: qcCheckout().dir },
    stdio: ['ignore', 'inherit', 'inherit'],
  });
  rmSync(root, { recursive: true, force: true });
  process.exit(child.exitCode ?? 1);
}
const root = process.env.QZ_SHARED_ROOT;
const qcDir = process.env.QC_DIR!;
const home = join(root, 'home');
if (homedir() !== home) throw new Error('this would touch the real home directory');
const config = join(home, '.qoder');
const ws = join(root, 'ws');
mkdirSync(config);
mkdirSync(ws);
const mock = startMock();
const env: Record<string, string> = {
  PATH: process.env.PATH!, HOME: home, TERM: 'dumb', NO_COLOR: '1', GIT_CONFIG_NOSYSTEM: '1',
  BUN_RUNTIME_TRANSPILER_CACHE_PATH: join(root, 'bun-cache'),
};

const qc = [process.execPath, join(qcDir, 'packages/cli/bin.ts')];
const zoder = [binary];
const say = (text: string): Reply => ({ body: chat.text(text) + chat.end() });
const call = (name: string, input: object): Reply => ({ body: chat.tool(0, 'c1', name, JSON.stringify(input)) + chat.end('tool_calls') });

async function run(cmd: string[], ...args: string[]) {
  const child = Bun.spawn([...cmd, ...args], { cwd: ws, env: cmd === qc ? { ...env, ...brand } : env, stdin: 'ignore', stdout: 'pipe', stderr: 'pipe' });
  const timer = setTimeout(() => child.kill('SIGKILL'), 60_000);
  const [out, err] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text()]);
  await child.exited;
  clearTimeout(timer);
  return { code: child.exitCode, out, err };
}

let failed = 0;
function is(what: string, good: boolean, more: unknown = '') {
  if (!good) failed++;
  console.log(`${good ? 'ok  ' : 'FAIL'} ${what}${good ? '' : `\n    ${typeof more === 'string' ? more : JSON.stringify(more)}`}`);
}
/** What the last request to `key` said, in order. */
const said = (key: string) => (mock.requests(key).at(-1)?.body.messages ?? []).filter((m: any) => m.role !== 'system')
  .map((m: any) => `${m.role}:${typeof m.content === 'string' ? m.content : (m.content ?? []).map((b: any) => b.text ?? b.thinking ?? '').join('|')}`);
/** In this order; two prompts without an answer between them are one message. */
const has = (key: string, ...parts: string[]) => {
  const all = said(key).join('\n');
  let at = 0;
  return parts.every((p) => (at = all.indexOf(p, at) + 1) > 0);
};

try {
  const provider = (key: string, more = {}) => ({ baseUrl: `http://127.0.0.1:${mock.port}/${key}`, apiKey: 'k', models: [{ model: 'm1' }], ...more });
  writeFileSync(join(config, 'settings.json'), JSON.stringify({ providers: { p: provider('chat'), a: provider('anthropic', { protocol: 'anthropic' }) }, model: { name: 'p/m1' } }));

  // ---- sessions
  mock.register('chat', [say('answer-one'), say('answer-two'), call('Bash', { command: 'echo from-zoder' }), say('answer-three'), say('answer-four'), say('answer-five')]);
  const id = '11111111-2222-4333-8444-555555555555';
  let r = await run(qc, '-p', 'question-one', '--session-id', id);
  is('QC starts a session', r.code === 0 && r.out.includes('answer-one'), r);
  r = await run(zoder, '--list-sessions');
  is('zoder lists it', r.out.includes(id) && r.out.includes('question-one'), r);
  r = await run(zoder, '-p', 'question-two', '--resume', id);
  is('zoder goes on with it', r.code === 0 && r.out.includes('answer-two') && !r.err.includes('missing') && has('chat', 'question-one', 'answer-one', 'question-two'), [r, said('chat')]);
  r = await run(zoder, '-p', 'question-three', '--continue', '--yolo');
  is('zoder calls a tool in it', r.code === 0 && r.out.includes('answer-three'), r);
  r = await run(qc, '-p', 'question-four', '--resume', id);
  is('QC goes on after zoder', r.code === 0 && r.out.includes('answer-four') && has('chat', 'question-one', 'answer-one', 'question-two', 'answer-two', 'question-three', 'from-zoder', 'answer-three', 'question-four'), [r, said('chat')]);
  r = await run(zoder, '-p', 'question-five', '--continue');
  is('and zoder after QC', r.code === 0 && has('chat', 'question-one', 'answer-two', 'from-zoder', 'answer-four', 'question-five'), [r, said('chat')]);

  // The SDK and other hosts of QC choose ids like this, and Qoder accounts have
  // models that zoder does not know.
  const file = join(config, 'projects', ws.replace(/[^A-Za-z0-9]/g, '-'), `${id}.jsonl`);
  const records = readFileSync(file, 'utf8').trimEnd().split('\n').map((l) => JSON.parse(l));
  const asked = records.filter((o) => o.type === 'user' && !o.isMeta && JSON.stringify(o.message.content).includes('question-')).map((o) => o.uuid);
  const odd = asked.reduce((s, u, i) => s.replaceAll(`"${u}"`, i ? `"usr:${u}"` : '"first-turn"'), readFileSync(file, 'utf8'));
  writeFileSync(file, odd + JSON.stringify({ type: 'runtime-config', sessionId: id, model: 'auto', timestamp: new Date().toISOString() }) + '\n');
  mock.register('chat', [say('answer-six'), say('answer-seven')]);
  r = await run(zoder, '-p', 'question-six', '--resume', id);
  is('zoder understands ids and models of Qoder', asked.length === 5 && r.code === 0 && r.err.includes('"auto" of a Qoder account') && has('chat', 'question-one', 'answer-one', 'question-two', 'question-four', 'question-five', 'question-six'), [r, asked.length, said('chat')]);
  is('and is told where it is', said('chat').join().includes(`Primary working directory: ${ws}`));
  // As if it had been killed after the prompt, so that the next message follows it.
  const lines = readFileSync(file, 'utf8').trimEnd().split('\n').map((l) => JSON.parse(l));
  const five = lines.find((o) => o.uuid === `usr:${asked[4]}`);
  writeFileSync(file, lines.slice(0, lines.indexOf(five) + 1).map((o) => `${JSON.stringify(o)}\n`).join(''));
  await run(zoder, '-p', 'question-six', '--resume', id);
  const after = readFileSync(file, 'utf8').trimEnd().split('\n').map((l) => JSON.parse(l));
  is('zoder calls them by the same ids', after.some((o) => o.type === 'user' && o.uuid !== five.uuid && o.parentUuid === five.uuid));
  mock.register('chat', [say('answer-eight')]);
  r = await run(qc, '-p', 'question-eight', '--resume', id, '-m', 'p/m1');
  is('so QC finds the whole conversation', r.code === 0 && has('chat', 'question-one', 'question-two', 'question-five', 'question-six', 'question-eight'), [r, said('chat')]);

  // Signatures belong to one provider.
  const thought = { body: messages.start() + messages.thinking(0, 'deep-thought', 'sig-1') + messages.text(1, 'signed-answer') + messages.end() };
  mock.register('anthropic', [thought, thought]);
  const other = '21111111-2222-4333-8444-555555555555';
  await run(qc, '-p', 'think', '--session-id', other, '-m', 'a/m1');
  await run(zoder, '-p', 'again', '--resume', other, '-m', 'a/m1');
  const raw = JSON.stringify(mock.requests('anthropic').at(-1)?.body.messages ?? []);
  is('thinking of QC keeps its signature for the same provider', raw.includes('"signature":"sig-1"') && raw.includes('signed-answer'), raw);

  // QC gives each result the block with its call as parent.
  const twoCalls: Reply = { body: chat.tool(0, 'c1', 'Bash', '{"command":"echo out-A"}') + chat.tool(1, 'c2', 'Bash', '{"command":"echo out-B"}') + chat.end('tool_calls') };
  mock.register('chat', [twoCalls, say('both-ran'), say('go-on')]);
  const parallel = '41111111-2222-4333-8444-555555555555';
  await run(qc, '-p', 'run-two', '--session-id', parallel, '--yolo');
  r = await run(zoder, '-p', 'and-then', '--resume', parallel);
  is('zoder keeps the results of tools that ran together', r.code === 0 && has('chat', 'run-two', 'out-A', 'out-B', 'both-ran', 'and-then') && !said('chat').join().includes('interrupted'), [r, said('chat')]);

  // Either goes on after a compaction of the other.
  const long = 'long '.repeat(3000);
  const squeezed = '51111111-2222-4333-8444-555555555555';
  mock.register('chat', [say('a-one'), say('a-two'), say('<summary>ZODER-SUMMARY</summary>'), say('a-three')]);
  await run(zoder, '-p', `q-one ${long}`, '--session-id', squeezed);
  await run(zoder, '-p', 'q-two', '--resume', squeezed);
  await run(zoder, '-p', '/compact', '--resume', squeezed);
  r = await run(qc, '-p', 'q-three', '--resume', squeezed);
  is('QC goes on after a compaction of zoder', r.code === 0 && has('chat', 'ZODER-SUMMARY', 'q-three') && !said('chat').join().includes('q-one'), [r, said('chat')]);
  const packed = '61111111-2222-4333-8444-555555555555';
  mock.register('chat', [say('b-one'), say('b-two'), say('<summary>QC-SUMMARY</summary>'), say('b-three'), say('b-four'), say('<summary>LAST-SUMMARY</summary>'), say('b-five')]);
  await run(qc, '-p', `q-one ${long}`, '--session-id', packed);
  await run(qc, '-p', 'q-two', '--resume', packed);
  await run(qc, '-p', '/compact', '--resume', packed);
  r = await run(zoder, '-p', `q-three ${long}`, '--resume', packed);
  is('zoder goes on after a compaction of QC', r.code === 0 && has('chat', 'QC-SUMMARY', 'b-two', 'q-three') && !said('chat').join().includes('q-one'), [r, said('chat')]);
  await run(zoder, '-p', 'q-four', '--resume', packed);
  await run(zoder, '-p', '/compact', '--resume', packed);
  const summed = readFileSync(join(config, 'projects', ws.replace(/[^A-Za-z0-9]/g, '-'), `${packed}.jsonl`), 'utf8').trimEnd().split('\n').filter((l) => l.includes('LAST-SUMMARY'));
  is('and still knows where it is after its own', summed.length === 1 && summed[0]!.includes('Primary working directory'), summed);

  // A turn that failed is not an answer.
  const failing = '71111111-2222-4333-8444-555555555555';
  mock.register('chat', [{ status: 400, body: '{"error":{"message":"bad-thing"}}' }, say('fine')]);
  await run(qc, '-p', 'will-fail', '--session-id', failing);
  r = await run(zoder, '-p', 'try-again', '--resume', failing);
  is('zoder does not send errors of QC as answers', r.code === 0 && has('chat', 'will-fail', 'try-again') && !said('chat').join().includes('bad-thing'), [r, said('chat')]);

  // One that zoder never opened, and that just changed.
  mock.register('chat', [say('fresh')]);
  const third = '31111111-2222-4333-8444-555555555555';
  await run(qc, '-p', 'mine', '--session-id', third);
  r = await run(zoder, '--delete-session', third);
  is('zoder does not delete what QC may have open', r.code === 1 && r.err.includes('may still be open') && (await run(zoder, '--list-sessions')).out.includes(third), r);

  // ---- goals, shared in both directions
  const goalFromQc = '81111111-2222-4333-8444-555555555555';
  mock.register('chat', [
    call('CreateGoal', { objective: 'Shared from QC', max_turns: 5 }),
    say('qc-turn-1'),
    call('GetGoal', {}),
    call('UpdateGoal', { status: 'complete' }),
    say('zoder-finished'),
    call('GetGoal', {}),
    say('qc-sees-empty'),
  ]);
  r = await run(qc, '-p', 'start goal', '--max-turns', '2', '--session-id', goalFromQc);
  is('QC creates a persisted goal', r.code === 1 && existsSync(join(config, 'projects', ws.replace(/[^A-Za-z0-9]/g, '-'), 'goals', `${goalFromQc}.json`)), r);
  r = await run(zoder, '-p', 'resume goal', '--resume', goalFromQc);
  const zoderGetReq = JSON.stringify(mock.requests('chat').at(-3)?.body.messages ?? []);
  is('zoder resumes QC goal and completes it', r.code === 0 && zoderGetReq.includes('Shared from QC') && !existsSync(join(config, 'projects', ws.replace(/[^A-Za-z0-9]/g, '-'), 'goals', `${goalFromQc}.json`)), [r, zoderGetReq]);
  r = await run(qc, '-p', 'verify cleared', '--resume', goalFromQc);
  is('QC sees completed goal cleared by zoder', r.code === 0 && JSON.stringify(mock.requests('chat').at(-1)?.body.messages ?? []).includes('No active goal.'), r);

  const goalFromZoder = '91111111-2222-4333-8444-555555555555';
  mock.register('chat', [
    call('CreateGoal', { objective: 'Shared from zoder', max_turns: 5 }),
    say('zoder-turn-1'),
    call('GetGoal', {}),
    call('UpdateGoal', { status: 'complete' }),
    say('qc-finished'),
  ]);
  r = await run(zoder, '-p', 'start zoder goal', '--max-turns', '2', '--session-id', goalFromZoder);
  is('zoder creates a persisted goal', r.code === 1 && existsSync(join(config, 'projects', ws.replace(/[^A-Za-z0-9]/g, '-'), 'goals', `${goalFromZoder}.json`)), r);
  r = await run(qc, '-p', 'resume zoder goal', '--resume', goalFromZoder);
  const qcGetReq = JSON.stringify(mock.requests('chat').at(-2)?.body.messages ?? []);
  is('QC resumes zoder goal and completes it', r.code === 0 && qcGetReq.includes('Shared from zoder') && !existsSync(join(config, 'projects', ws.replace(/[^A-Za-z0-9]/g, '-'), 'goals', `${goalFromZoder}.json`)), [r, qcGetReq]);

  // ---- tasks, by both at once
  const { TaskStore } = await import(join(qcDir, 'packages/core/src/tasks/task-store.ts'));
  const store = new TaskStore(join(config, 'tasks'), 'both');
  env.QODER_TASK_LIST_ID = 'both';
  const each = 12;
  mock.register('chat', [...Array.from({ length: each }, (_, i) => ({ ...call('TaskCreate', { subject: `z${i}`, description: 'd' }), delay: 5 })), say('created')]);
  let running = true;
  const theirs = run(zoder, '-p', 'create', '--yolo').finally(() => (running = false));
  let made = 0;
  while (running || made < each) {
    await store.createTask({ subject: `q${made++}`, description: 'd' });
    await Bun.sleep(5);
  }
  r = await theirs;
  const list = await store.listTasks();
  is('tasks made at the same time all exist', r.code === 0 && list.length === made + each && list.filter((t: any) => t.subject.startsWith('z')).length === each, [r, made, list.length]);

  // Whoever has a task is waited for.
  mock.register('chat', [call('TaskUpdate', { taskId: '1', status: 'completed' }), say('updated')]);
  let released = 0;
  let update: Promise<unknown>;
  await store.withTaskMutation('1', async () => {
    update = run(zoder, '-p', 'update', '--yolo').then(() => Date.now());
    while (mock.requests('chat').length === 0) await Bun.sleep(10);
    await Bun.sleep(700);
    is('zoder waits for the task that QC has', (await store.getTask('1')).status === 'pending');
    released = Date.now();
  });
  is('and goes on after that', ((await update!) as number) > released && (await store.getTask('1')).status === 'completed');
  delete env.QODER_TASK_LIST_ID;

  // ---- worktrees (zoder <-> QC bidirectional resume & ownership)
  const gitWs = join(root, 'git-ws');
  mkdirSync(gitWs);
  const runAt = async (dir: string, cmd: string[], ...args: string[]) => {
    const child = Bun.spawn([...cmd, ...args], { cwd: dir, env: cmd === qc ? { ...env, ...brand } : env, stdin: 'ignore', stdout: 'pipe', stderr: 'pipe' });
    const timer = setTimeout(() => child.kill('SIGKILL'), 60_000);
    const [out, err] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text()]);
    await child.exited;
    clearTimeout(timer);
    return { code: child.exitCode, out, err };
  };
  for (const argv of [
    ['git', 'init', '-q', '.'],
    ['git', 'config', 'user.name', 't'],
    ['git', 'config', 'user.email', 't@e'],
  ]) Bun.spawnSync(argv, { cwd: gitWs, env });
  writeFileSync(join(gitWs, 'base.txt'), 'hello\n');
  writeFileSync(join(gitWs, '.gitignore'), '.qoder/\n');
  Bun.spawnSync(['git', 'add', '.'], { cwd: gitWs, env });
  Bun.spawnSync(['git', 'commit', '-qm', 'init'], { cwd: gitWs, env });

  // 1. zoder enters a worktree and exits process -> worktree stays on disk, ownerPid=0;
  //    QC resumes it from main checkout, sees the worktree cwd, and can exit cleanly.
  const zWtSess = '81111111-2222-4333-8444-555555555555';
  mock.register('chat', [
    call('EnterWorktree', { name: 'shared-z' }),
    say('entered-by-zoder'),
    call('Bash', { command: 'pwd -P' }),
    say('resumed-by-qc'),
  ]);
  r = await runAt(gitWs, zoder, '-p', 'enter-wt', '--session-id', zWtSess, '--yolo');
  const zWtPath = join(gitWs, '.qoder/worktrees/shared-z');
  const zOwnerPath = join(gitWs, '.git/worktrees/shared-z/qoder-worktree.json');
  const zOwner = existsSync(zOwnerPath) ? JSON.parse(readFileSync(zOwnerPath, 'utf8')) : null;
  is('zoder enters worktree and releases PID on -p exit', r.code === 0 && existsSync(zWtPath) && zOwner?.ownerSessionId === zWtSess && zOwner?.ownerPid === 0, [r, zOwner]);

  // Another session (QC) cannot remove zoder's worktree!
  const otherSess = '82111111-2222-4333-8444-555555555555';
  mock.register('chat', [
    call('EnterWorktree', { path: zWtPath }),
    call('ExitWorktree', { action: 'remove', discard_changes: true }),
    say('could-not-remove'),
  ]);
  r = await runAt(gitWs, qc, '-p', 'try-steal', '--session-id', otherSess, '--yolo');
  is('QC other session cannot remove zoder worktree', r.code === 0 && existsSync(zWtPath), [r]);

  // QC resumes zoder's worktree session from INSIDE the worktree!
  mock.register('chat', [call('Bash', { command: 'pwd -P' }), say('qc-in-wt')]);
  r = await runAt(zWtPath, qc, '-p', 'check-cwd', '--resume', zWtSess, '--yolo');
  is('QC resumes zoder worktree session from inside worktree', r.code === 0 && said('chat').join('\n').includes(zWtPath), [r, said('chat')]);

  // 2. QC enters a worktree -> zoder resumes from inside AND outside, and handles disappeared worktree.
  const qWtSess = '83111111-2222-4333-8444-555555555555';
  mock.register('chat', [call('EnterWorktree', { name: 'shared-q' }), say('entered-by-qc')]);
  r = await runAt(gitWs, qc, '-p', 'qc-enter', '--session-id', qWtSess, '--yolo');
  const qWtPath = join(gitWs, '.qoder/worktrees/shared-q');
  is('QC enters worktree', r.code === 0 && existsSync(qWtPath), r);

  // zoder another session cannot remove QC's worktree.
  const zOtherSess = '84111111-2222-4333-8444-555555555555';
  mock.register('chat', [
    call('EnterWorktree', { path: qWtPath }),
    call('ExitWorktree', { action: 'remove', discard_changes: true }),
    say('refused'),
  ]);
  r = await runAt(gitWs, zoder, '-p', 'steal-qc', '--session-id', zOtherSess, '--yolo');
  is('zoder other session cannot remove QC worktree', r.code === 0 && existsSync(qWtPath) && said('chat').join('\n').includes('does not own the worktree'), [r, said('chat')]);

  // zoder resumes QC's session from INSIDE qWtPath and runs Bash in qWtPath.
  mock.register('chat', [call('Bash', { command: 'pwd -P' }), say('zoder-in-qc-wt')]);
  r = await runAt(qWtPath, zoder, '-p', 'where-am-i', '--resume', qWtSess, '--yolo');
  is('zoder resumes QC worktree session from inside worktree', r.code === 0 && said('chat').join('\n').includes(qWtPath), [r, said('chat')]);

  // Remove qWtPath externally -> zoder resumes cleanly from main checkout, warns, and stays in gitWs.
  Bun.spawnSync(['git', 'worktree', 'remove', '--force', qWtPath], { cwd: gitWs, env });
  mock.register('chat', [call('Bash', { command: 'pwd -P' }), say('recovered')]);
  r = await runAt(gitWs, zoder, '-p', 'after-disappeared', '--resume', qWtSess, '--yolo');
  is('zoder handles disappeared worktree on resume', r.code === 0 && r.err.includes('no longer exists') && said('chat').join('\n').includes(gitWs), [r, said('chat')]);

  // ---- named workflows: both programs in the same directory list the same workflows
  const wfProjectDir = join(ws, '.qoder/workflows');
  const wfUserDir = join(config, 'workflows');
  mkdirSync(wfProjectDir, { recursive: true });
  mkdirSync(wfUserDir, { recursive: true });
  writeFileSync(join(wfProjectDir, 'shared-proj.js'), `export const meta = { name: 'shared-proj', description: 'Project shared workflow' };\nreturn 'p';\n`);
  writeFileSync(join(wfProjectDir, 'override-me.js'), `export const meta = { name: 'override-me', description: 'Project wins over user' };\nreturn 'proj';\n`);
  writeFileSync(join(wfUserDir, 'override-me.js'), `export const meta = { name: 'override-me', description: 'User loses to project' };\nreturn 'user';\n`);
  writeFileSync(join(wfUserDir, 'shared-user.js'), `export const meta = { name: 'shared-user', description: 'User shared workflow' };\nreturn 'u';\n`);
  writeFileSync(join(wfProjectDir, 'broken-wf.js'), `const broken = true;\n`);

  mock.register('chat', [say('listed-qc'), say('listed-zoder')]);
  const rQcWf = await run(qc, '-p', 'list workflows', '-o', 'stream-json');
  const rZoderWf = await run(zoder, '-p', 'list workflows', '-o', 'stream-json');
  const qcOnlySkills = new Set(['simplify', 'review', 'debug', 'quest', 'batch', 'mcp-config', 'loop', 'run', 'verify', 'run-skill-generator', 'deep-research']);
  const extractSkills = (out: string) => {
    const init = out.split('\n').filter(Boolean).map((l) => { try { return JSON.parse(l); } catch { return null; } }).find((f) => f?.type === 'system' && f?.subtype === 'init');
    return ((init?.skills ?? []) as string[]).filter((s) => !qcOnlySkills.has(s)).sort();
  };
  const qcWfSkills = extractSkills(rQcWf.out);
  const zoderWfSkills = extractSkills(rZoderWf.out);
  const wfReqPair = mock.requests('chat').slice(-2).map((req) => JSON.stringify(req.body.messages));
  is(
    'both programs list the same workflows in the same directory',
    rQcWf.code === 0 &&
      rZoderWf.code === 0 &&
      JSON.stringify(qcWfSkills) === JSON.stringify(zoderWfSkills) &&
      zoderWfSkills.includes('shared-proj') &&
      zoderWfSkills.includes('shared-user') &&
      zoderWfSkills.includes('override-me') &&
      zoderWfSkills.includes('workflow-authoring') &&
      !zoderWfSkills.includes('broken-wf') &&
      !zoderWfSkills.includes('deep-research') &&
      wfReqPair.every((m) => m.includes('- override-me: Project wins over user') && m.includes('- shared-proj: Project shared workflow') && m.includes('- shared-user: User shared workflow')),
    { qcWfSkills, zoderWfSkills, rQcWf: rQcWf.code, rZoderWf: rZoderWf.code },
  );
  rmSync(wfProjectDir, { recursive: true, force: true });
  rmSync(wfUserDir, { recursive: true, force: true });

  // ---- rules
  const local = join(ws, '.qoder/settings.local.json');
  const text = readFileSync(join(config, 'settings.json'), 'utf8');
  is('no run changed the settings', JSON.parse(text).model.name === 'p/m1' && !existsSync(local));

  // ---- credentials
  const { MCPOAuthTokenStorage } = await import(join(qcDir, 'packages/core/src/mcp/oauth-token-storage.ts'));
  const { lockMcpOAuthCredential } = await import(join(qcDir, 'packages/core/src/mcp/oauthFileLock.ts'));
  const server = { type: 'http', url: 'https://H.example:443/mcp/', headers: { 'X-b': '2', 'X-a': 'é"' } };
  writeFileSync(join(config, 'settings.json'), JSON.stringify({ ...JSON.parse(text), mcpServers: { w: server, other: { url: 'https://other.example/' } } }));
  const stored = MCPOAuthTokenStorage.forServer('w', server);
  const others = MCPOAuthTokenStorage.forServer('other', { url: 'https://other.example/' });
  for (const s of [stored, others]) await s.saveToken('w', { accessToken: 'tok', refreshToken: 'ref', tokenType: 'Bearer', issuer: 'https://i', expiresAt: Date.now() + 3_600_000 }, 'client', 'https://i/token');
  const status = JSON.parse((await run(zoder, 'mcp', 'status', '--json')).out);
  is('zoder knows who signed in with QC', status.length === 2 && status.every((s: any) => s.signed_in && s.refreshable), status);
  const lock = await lockMcpOAuthCredential('refresh', stored.credentialKey('w'));
  const out = run(zoder, 'mcp', 'logout', 'w');
  await Bun.sleep(700);
  is('zoder waits while QC refreshes', (await stored.getCredentials('w'))?.token.accessToken === 'tok');
  await lock.release();
  r = await out;
  is('zoder signs out for both, of one server only', r.code === 0 && (await stored.getCredentials('w')) === null && (await others.getCredentials('other')) !== null, r);

  // What zoder saves, QC can read.
  const script = `import json, sys
sys.path[:0] = [${JSON.stringify(join(import.meta.dir, '../fixtures/oauth'))}, ${JSON.stringify(join(import.meta.dir, '../fixtures/mcp'))}]
from oauth_server import OAuth, Place
web = OAuth(["names=echo"])
place = Place(${JSON.stringify(join(root, 'place'))}, {"w": {"url": web.url}})
print(json.dumps({"code": place.run(${JSON.stringify(binary)}, "login", "w")[0], "url": web.url}))`;
  const login = Bun.spawnSync(['python3', '-c', script], { env: { ...env, PYTHONDONTWRITEBYTECODE: '1' } });
  const got = JSON.parse(login.stdout.toString() || '{}');
  // QC settles on one directory when it starts.
  copyFileSync(join(root, 'place/config/mcp-oauth-tokens.json'), join(config, 'mcp-oauth-tokens.json'));
  const mine = await MCPOAuthTokenStorage.forServer('w', { url: got.url }).getCredentials('w');
  is('QC knows who signed in with zoder', got.code === 0 && mine?.token.accessToken?.length > 0 && mine?.clientId === 'client-1' && mine?.issuer === mine?.token.issuer, [login.stderr.toString(), mine && Object.keys(mine)]);
  is('no lock is left', readdirSync(join(config, 'mcp-oauth-locks')).length === 0 && !existsSync(join(config, 'mcp-oauth-tokens.json.lock')));
} catch (e) {
  is(String(e instanceof Error ? e.stack : e), false);
} finally {
  mock.stop();
}
process.exit(failed === 0 ? 0 : 1);

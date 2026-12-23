// Runs the TypeScript SDK against this build through adapters/typescript.
//
//   node tests/sdk/ts-smoke.mjs
//
// TSSDK_DIR is a checkout of the SDK with its dependencies installed (default
// ~/Projects/qoder-agent-sdk-typescript). It is only read; the version that the
// adapter was written for is copied to .zig-cache/tssdk and bundled there.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import { homedir, tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const VERSION = '5daa410e';
const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const binary = process.env.ZIG_SDK_BIN ?? join(root, 'zig-out/bin/qodercli-zig');
const source = process.env.TSSDK_DIR ?? join(homedir(), 'Projects/qoder-agent-sdk-typescript');
if (!existsSync(binary)) throw new Error(`${binary} is missing; run \`zig build\` first`);

function prepare() {
  const base = join(root, '.zig-cache/tssdk', VERSION);
  // As deep as the sources, which read the package.json two levels up.
  const bundle = join(base, 'out/core/sdk.mjs');
  if (!existsSync(bundle)) {
    rmSync(base, { recursive: true, force: true });
    mkdirSync(base, { recursive: true });
    const archive = execFileSync('git', ['-C', source, 'archive', VERSION, 'src', 'package.json', 'tsconfig.json'], { maxBuffer: 1 << 28 });
    execFileSync('tar', ['x', '-C', base], { input: archive });
    symlinkSync(join(source, 'node_modules'), join(base, 'node_modules'));
    execFileSync(join(source, 'node_modules/.bin/esbuild'), ['src/index.ts', '--bundle', '--platform=node', '--format=esm', '--packages=external', '--outfile=out/core/sdk.mjs', '--log-level=error'], { cwd: base, stdio: 'inherit' });
  }
  return bundle;
}

// ---- a model that calls the tool the prompt names ------------------------------

const seen = [];
const server = http.createServer(async (req, res) => {
  let text = '';
  for await (const chunk of req) text += chunk;
  const body = JSON.parse(text);
  seen.push({ model: body.model, auth: req.headers.authorization });
  const at = body.messages.findLastIndex((m) => m.role === 'user');
  const content = body.messages[at].content;
  const prompt = typeof content === 'string' ? content : content.at(-1).text;
  const answered = body.messages.slice(at).some((m) => m.role === 'tool');
  const tool = body.tools?.find((t) => prompt.includes(t.function.name));
  const value = /"([^"]*)"/.exec(prompt)?.[1];
  const delta = tool && !answered
    ? { role: 'assistant', tool_calls: [{ index: 0, id: `call_${seen.length}`, type: 'function', function: { name: tool.function.name, arguments: JSON.stringify({ value }) } }] }
    : { role: 'assistant', content: 'ok' };
  res.writeHead(200, { 'content-type': 'text/event-stream', connection: 'close' });
  const send = (d, finish) => res.write(`data: ${JSON.stringify({ id: 'c', object: 'chat.completion.chunk', model: body.model, choices: [{ index: 0, delta: d, finish_reason: finish }] })}\n\n`);
  send(delta, null);
  send({}, delta.tool_calls ? 'tool_calls' : 'stop');
  res.end('data: [DONE]\n\n');
});
await new Promise((ready) => server.listen(0, '127.0.0.1', ready));
const url = `http://127.0.0.1:${server.address().port}/v1`;

const place = realpathSync(mkdtempSync(join(tmpdir(), 'qz-ts-')));
for (const name of ['ws', 'config', 'state', 'home']) mkdirSync(join(place, name));
writeFileSync(join(place, 'config/settings.json'), JSON.stringify({ model: { name: 'p/m1' }, providers: { p: { baseUrl: url, apiKey: 'test-key', models: [{ model: 'm1' }] } } }));

const sdk = await import(pathToFileURL(prepare()).href);
const { qodercliZig, buildArgs } = await import(pathToFileURL(join(root, 'adapters/typescript/qodercli-zig-transport.ts')).href);
const { z } = await import(pathToFileURL(join(source, 'node_modules/zod/index.js')).href);

const base = {
  auth: sdk.qodercliAuth(),
  transport: qodercliZig(binary),
  cwd: join(place, 'ws'),
  env: { PATH: process.env.PATH, HOME: join(place, 'home'), QODER_CONFIG_DIR: join(place, 'config'), QODERCLI_ZIG_HOME: join(place, 'state') },
};
const calls = [];
let hold = null;
const probe = sdk.tool('probe', 'Probe a value.', { value: z.string() }, async ({ value }) => {
  calls.push(value);
  if (hold) await hold;
  return { content: [{ type: 'text', text: `got ${value}` }] };
});
const servers = () => ({ box: sdk.createSdkMcpServer({ name: 'box', tools: [probe] }) });

/** A conversation whose messages are sent one by one. */
function conversation(options) {
  const queue = [];
  let wake = () => {};
  let ended = false;
  const prompt = (async function* () {
    for (;;) {
      while (queue.length > 0) yield { type: 'user', message: { role: 'user', content: queue.shift() }, parent_tool_use_id: null, session_id: '' };
      if (ended) return;
      await new Promise((r) => (wake = r));
    }
  })();
  const q = sdk.query({ prompt, options: { ...base, ...options } });
  const messages = q[Symbol.asyncIterator]();
  return {
    q,
    say(text) {
      queue.push(text);
      wake();
    },
    async result() {
      for (;;) {
        const { value, done } = await messages.next();
        if (done) throw new Error('no result');
        if (value.type === 'result') return value;
      }
    },
    async end() {
      ended = true;
      wake();
      while (!(await messages.next()).done);
    },
  };
}

const cases = {
  async 'one turn'() {
    let last;
    for await (const m of sdk.query({ prompt: 'Say ok.', options: base })) if (m.type === 'result') last = m;
    assert.equal(last.result, 'ok');
  },

  async 'several turns, an interrupt, and another turn'() {
    const c = conversation({ mcpServers: servers(), permissionMode: 'bypassPermissions', allowDangerouslySkipPermissions: true });
    c.say('Say ok.');
    assert.equal((await c.result()).result, 'ok');
    let release;
    hold = new Promise((r) => (release = r));
    const before = calls.length;
    c.say('Use mcp__box__probe with "one".');
    while (calls.length === before) await new Promise((r) => setTimeout(r, 10));
    await c.q.interrupt();
    const stopped = await c.result();
    release();
    hold = null;
    assert.equal(stopped.terminal_reason, 'aborted_tools');
    c.say('Say ok.');
    assert.equal((await c.result()).result, 'ok');
    await c.end();
  },

  async 'permission answers'() {
    const start = calls.length;
    const titles = [];
    const canUseTool = async (name, input, context) => {
      titles.push(context.title);
      if (input.value === 'no') return { behavior: 'deny', message: 'refused' };
      return { behavior: 'allow', updatedInput: input.value === 'change' ? { value: 'changed' } : input };
    };
    const c = conversation({ mcpServers: servers(), canUseTool });
    for (const word of ['yes', 'no', 'change']) {
      c.say(`Use mcp__box__probe with "${word}".`);
      assert.equal((await c.result()).is_error, false);
    }
    await c.end();
    assert.deepEqual(calls.slice(start), ['yes', 'changed']);
    assert.equal(titles[0], 'probe (box MCP Server)');
  },

  async 'a model from the host'() {
    let last;
    const resolveModel = async () => ({ model: { provider: 'other', model: 'x1', api_key: 'secret-key', url, style: 'openai' } });
    for await (const m of sdk.query({ prompt: 'Say ok.', options: { ...base, resolveModel } })) if (m.type === 'result') last = m;
    assert.equal(last.result, 'ok');
    assert.ok(seen.some((r) => r.model === 'x1' && r.auth === 'Bearer secret-key'));
  },

  async 'a failed turn is a result, not a crash'() {
    let last;
    const resolveModel = async () => ({ model: 'nowhere/none' });
    for await (const m of sdk.query({ prompt: 'Say ok.', options: { ...base, resolveModel } })) if (m.type === 'result') last = m;
    assert.equal(last.is_error, true);
  },

  async 'a program that cannot start'() {
    await assert.rejects(async () => {
      for await (const _ of sdk.query({ prompt: 'x', options: { ...base, transport: qodercliZig('/no/such/program') } }));
    });
  },

  async 'options that are not supported'() {
    for (const name of ['plugins', 'extensions']) assert.throws(() => buildArgs({ [name]: [{}] }), new RegExp(`"${name}" is not supported`));
    assert.throws(() => buildArgs({ securityScan: {} }), /not supported/);
    const args = buildArgs({ mcpServers: { a: { type: 'sdk', name: 'a', instance: {}, tools: [{ name: 'x y', permission_policy: 'always_deny' }] } } });
    assert.equal(args[args.indexOf('--settings') + 1], '{"permissions":{"allow":[],"ask":[],"deny":["mcp__a__x_y"]}}');
    const other = buildArgs({ mcpToolPolicies: { 搜索: [{ name: 'x', permission_policy: 'always_deny' }] } });
    assert.match(other[other.indexOf('--settings') + 1], /"mcp__u_[0-9a-f]{12}__x"/);
    assert.throws(() => buildArgs({ mcpToolPolicies: { '.': [{ name: 'x', permission_policy: 'always_deny' }] } }), /Invalid MCP tool policy name/);
    assert.equal(args[args.indexOf('--mcp-config') + 1], '{"mcpServers":{"a":{"type":"sdk","name":"a"}}}');
  },
};

let failed = 0;
for (const [name, run] of Object.entries(cases)) {
  let timer;
  const limit = new Promise((_, reject) => (timer = setTimeout(reject, 15_000, new Error('not finished after 15 s'))));
  try {
    await Promise.race([run(), limit]);
    console.log(`ok   ${name}`);
  } catch (e) {
    failed += 1;
    console.log(`FAIL ${name}\n     ${String(e?.stack ?? e).replaceAll('\n', '\n     ')}`);
  } finally {
    clearTimeout(timer);
  }
}
rmSync(place, { recursive: true, force: true });
console.log(`${Object.keys(cases).length - failed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);

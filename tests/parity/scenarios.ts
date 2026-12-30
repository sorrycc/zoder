import { deflateSync } from 'node:zlib';
import { chat, gemini, messages, responses, type Reply } from './sse.ts';

export interface Scenario {
  name: string;
  args: string[];
  replies: Reply[];
  /** What agents get, by their whole prompt. */
  agents?: Record<string, Reply[]>;
  exit: number;
  /** Provider fields; `baseUrl` and `apiKey` are filled in by the runner. */
  provider?: Record<string, unknown>;
  /** What a second provider, `<name>-other`, has different. */
  other?: Record<string, unknown>;
  /** Extra keys merged into the user settings. */
  settings?: Record<string, unknown>;
  noProvider?: boolean;
  /** Model passed with -m; null omits the flag. */
  model?: string | null;
  /** 'settings' omits the flag. */
  format?: 'text' | 'json' | 'stream-json' | 'settings';
  stdin?: string;
  env?: Record<string, string | undefined>;
  /** Files written below the working directory, or below $HOME when they start with "~/". */
  files?: Record<string, string>;
  /** Shell script run in the working directory before the test. */
  setup?: string;
  /** Sent once the first request has been received. */
  signal?: 'SIGINT' | 'SIGTERM' | 'SIGHUP';
  /** Exact number of model requests. */
  requests?: number;
  /** Paths of intended differences, each explained in ALLOWED_DIFFS.md. */
  differs?: string[];
  /** Expected exit code of `zoder` when `'exit'` is in `differs`. */
  zigExit?: number;
  /** Extra assertions on the normalized `zoder` outcome when `differs` skips QC comparison. */
  zigCheck?: (zig: { exit: number | null; stdout: any; stderr: string; requests: any[]; opening: string[] }) => string[];
  /** Starts of prompt lines that only this scenario leaves out. */
  omitted?: string[];
  /** Takes many seconds on both sides; started first. */
  slow?: boolean;
  /** Arguments of further runs in the same directories; `exit` is that of the last. */
  then?: string[][];
  /** Optional shell scripts run in the working directory before each `then[i]` run. */
  between?: (string | undefined)[];
  /** Compare frames of background tasks without their position. */
  unordered?: boolean;
  /** Tool names whose full declarations (description and input schema) are compared against QC. */
  compareTools?: string[];
}

/** One answer that calls tools. `<ws>` stands for the working directory. */
let calls = 0;
const use = (...list: [string, object][]): Reply => ({
  body: list.map(([name, input], i) => chat.tool(i, `call_${++calls}`, name, JSON.stringify(input))).join('') + chat.end('tool_calls'),
});
const sized = (r: Reply, tokens: number): Reply => ({ body: r.body.replace('"prompt_tokens":10', `"prompt_tokens":${tokens}`) });
const say = (s: string): Reply => ({ body: chat.text(s) + chat.end() });
/** Sizes in the boundary frame at `index`: the tools and context of QC are larger. */
const counts = (index: number) => ['messages_summarized', 'post_tokens', 'pre_tokens'].map((k) => `stdout[${index}].compact_metadata.${k}`);
const tooLong: Reply = { status: 400, body: JSON.stringify({ error: { message: "This model's maximum context length is 128000 tokens", code: 'context_length_exceeded' } }) };
const sessionId ='11111111-2222-4333-8444-555555555555';
const otherId = '21111111-2222-4333-8444-555555555555';
const small = { models: [{ model: 'm1', contextWindow: 60_000, maxOutputTokens: 4_000 }] };

const hello: Reply = { body: chat.text('hel') + chat.text('lo') + chat.end() };
const nope: Reply = { body: chat.text('let me') + chat.tool(0, 'call_1', 'Nope', '{"a":') + chat.args(0, '1}') + chat.end('tool_calls') };
const cut = (text: string): Reply => ({ body: chat.text(text) });
const httpError = (status: number, error: object, headers?: Record<string, string>): Reply => ({ status, headers, body: JSON.stringify({ error }) });
const claude = { protocol: 'anthropic', authType: 'api-key', models: [{ model: 'm1' }] };
const thinkingClaude = { ...claude, models: [{ model: 'm1', capabilities: { thinking: { modes: ['enabled'] } } }] };
const gpt = { protocol: 'openai-responses', models: [{ model: 'm1', capabilities: { thinking: { modes: ['adaptive'], supportsEffort: true } } }] };
const google = { protocol: 'gemini', authType: 'google-api-key', models: [{ model: 'm1' }] };
const user = (content: unknown, extra: object = {}) => JSON.stringify({ type: 'user', message: { role: 'user', content }, ...extra }) + '\n';
const streamIn = ['-p', '--input-format', 'stream-json'];
const git = (rest: string) => `git init -q -b main . && git config user.name 'Repo User' && git config user.email r@example.com && ${rest}`;
const helloClaude: Reply = { body: messages.start() + messages.text(0, 'hello') + messages.end() };
const helloGoogle: Reply = { body: gemini.parts([{ text: 'hello' }], 'STOP') };
const helloResponses: Reply = { body: responses.start() + responses.text(0, 'hello') + responses.end() };
const png16 = 'iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAGUlEQVR42mP4z8CAFeEQ/s8wqmFUw/DVAACR6v8BNLV1nQAAAABJRU5ErkJggg==';
const jpeg11 = '/9j/2wBDAAYEBQYFBAYGBQYHBwYIChAKCgkJChQODwwQFxQYGBcUFhYaHSUfGhsjHBYWICwgIyYnKSopGR8tMC0oMCUoKSj/2wBDAQcHBwoIChMKChMoGhYaKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCj/wAARCAALAAsDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAb/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFQEBAQAAAAAAAAAAAAAAAAAABgf/xAAUEQEAAAAAAAAAAAAAAAAAAAAA/9oADAMBAAIRAxEAPwCPAEVpf//Z';
const imageMaxRawBytes = (5 * 1024 * 1024 * 3) / 4; // 3,932,160 raw bytes -> 5 MiB base64
const sizedPngBase64 = (size: number) => {
  const raw = Buffer.from(png16, 'base64');
  const pad = size - raw.length - 14;
  const body = Buffer.alloc(6 + pad, 0x41);
  body.write('tEXt', 0, 'ascii');
  body[4] = 0x6b; // 'k'
  body[5] = 0x00;
  const chunk = Buffer.alloc(4 + body.length + 4);
  chunk.writeUInt32BE(body.length - 4, 0);
  body.copy(chunk, 4);
  chunk.writeUInt32BE(Bun.hash.crc32(body) >>> 0, 4 + body.length);
  return Buffer.concat([raw.subarray(0, raw.length - 12), chunk, raw.subarray(raw.length - 12)]).toString('base64');
};
const writePng = (name: string) => `python3 -c "import base64; open('${name}','wb').write(base64.b64decode('${png16}'))"`;
const writeTruncPng = (name: string) => `python3 -c "import base64; open('${name}','wb').write(base64.b64decode('${png16}')[:-12])"`;
const writeHalfJpeg = (name: string) => `python3 -c "import base64; b = base64.b64decode('${jpeg11}'); open('${name}','wb').write(b[:len(b)//2])"`;
const writeTrailingImages =
  `python3 -c "import base64; open('png_tail.png','wb').write(base64.b64decode('${png16}') + b'clipboard footer'); open('cam_tail.jpg','wb').write(base64.b64decode('${jpeg11}') + b'\\x00\\x00ftypmp42CAMERA')"`;
const writeOldRefusedSession = (sid: string) =>
  `python3 -c "import json, os, re, pathlib; cwd = os.getcwd(); enc = re.sub(r'[^A-Za-z0-9]', '-', cwd); rec = {'type':'user','message':{'role':'user','content':[{'type':'image','source':{'type':'base64','media_type':'image/png','data':'iVBORw0KGgo='}},{'type':'text','text':'old photo'}]},'uuid':'11111111-1111-4111-8111-111111111111','parentUuid':None,'timestamp':'2026-01-02T03:04:05.000Z','isSidechain':False,'cwd':cwd,'sessionId':'${sid}','userType':'external','entrypoint':'cli','version':'1.5.0'}; ans = {'type':'assistant','message':{'id':'m0','type':'message','role':'assistant','model':'m1','content':[{'type':'text','text':'prior'}],'stop_reason':'end_turn','stop_sequence':None},'uuid':'22222222-2222-4222-8222-222222222222','parentUuid':'11111111-1111-4111-8111-111111111111','timestamp':'2026-01-02T03:04:06.000Z','isSidechain':False,'cwd':cwd,'sessionId':'${sid}','userType':'external','entrypoint':'cli','version':'1.5.0'}; [((p := pathlib.Path(os.environ['HOME']) / root / 'projects' / enc), p.mkdir(parents=True, exist_ok=True), (p / '${sid}.jsonl').write_text(json.dumps(rec) + '\\n' + json.dumps(ans) + '\\n')) for root in ('.qoder',)]"`;
const refusedImage400 = (msg = 'Could not process image') => httpError(400, { type: 'invalid_request_error', message: msg });
const checkOmittedRecovery = (expectedRequests: number, opts: { warn?: boolean; systemFrame?: boolean; placeholderReqIndices?: number[]; noImageReqIndices?: number[] } = {}) =>
  (zig: { stdout: any; stderr: string; requests: any[] }): string[] => {
    const errs: string[] = [];
    if (zig.requests.length !== expectedRequests) errs.push(`zig sent ${zig.requests.length} requests, expected ${expectedRequests}`);
    if (opts.warn !== false && !zig.stderr.includes('omitted')) errs.push(`zig stderr missing omitted-image warning: ${JSON.stringify(zig.stderr)}`);
    if (opts.systemFrame !== false && !zig.stdout.some((f: any) => f.type === 'system' && f.subtype === 'image_omitted')) errs.push('zig stdout missing system/image_omitted frame');
    for (const idx of opts.placeholderReqIndices ?? []) {
      const text = JSON.stringify(zig.requests[idx]?.body ?? {});
      if (!text.includes('[Image omitted: the model provider rejected image content')) errs.push(`zig request[${idx}] missing omitted-image placeholder`);
    }
    for (const idx of opts.noImageReqIndices ?? []) {
      const text = JSON.stringify(zig.requests[idx]?.body ?? {});
      if (text.includes(png16) || text.includes('iVBORw0KGgo=')) errs.push(`zig request[${idx}] still contains refused image base64`);
    }
    return errs;
  };
const writeSizedPng = (name: string, size: number) =>
  `python3 -c "import base64, struct, zlib; raw = base64.b64decode('${png16}'); pad = ${size} - len(raw) - 14; data = b'k\\x00' + b'A' * pad; chunk = struct.pack('>I', len(data)) + b'tEXt' + data + struct.pack('>I', zlib.crc32(b'tEXt' + data) & 0xffffffff); out = raw[:-12] + chunk + raw[-12:]; assert len(out) == ${size}; open('${name}', 'wb').write(out)"`;
const writeSizedJpeg = (name: string, size: number) =>
  `python3 -c "import base64, struct; raw = base64.b64decode('${jpeg11}'); extra = ${size} - len(raw); parts = [raw[:2]];\nwhile extra > 0:\n seg = min(extra, 65537)\n if extra > seg and extra - seg < 4: seg = extra - 4\n parts.append(b'\\xff\\xfe' + struct.pack('>H', seg - 2) + b'A' * (seg - 4)); extra -= seg\nparts.append(raw[2:]); out = b''.join(parts); assert len(out) == ${size}; open('${name}', 'wb').write(out)"`;
const widePngBase64 = (w: number, h: number) => {
  const chunk = (kind: string, data: Uint8Array) => {
    const out = Buffer.alloc(12 + data.length);
    out.writeUInt32BE(data.length, 0);
    out.write(kind, 4, 4, 'ascii');
    Buffer.from(data).copy(out, 8);
    out.writeUInt32BE(Bun.hash.crc32(out.subarray(4, 8 + data.length)) >>> 0, 8 + data.length);
    return out;
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4); ihdr[8] = 8; ihdr[9] = 2;
  const row = Buffer.alloc(1 + w * 3, 210);
  row[0] = 0;
  const scan = Buffer.concat(Array.from({ length: h }, () => row));
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', ihdr),
    chunk('IDAT', deflateSync(scan)),
    chunk('IEND', Buffer.alloc(0)),
  ]).toString('base64');
};
const writeWidePng = (name: string, w: number, h: number) =>
  `python3 -c "import struct, zlib; ch = lambda k, d: struct.pack('>I', len(d)) + k + d + struct.pack('>I', zlib.crc32(k + d) & 0xffffffff); ihdr = struct.pack('>IIBBBBB', ${w}, ${h}, 8, 2, 0, 0, 0); scan = (b'\\x00' + b'\\xd2' * (${w} * 3)) * ${h}; open('${name}', 'wb').write(b'\\x89PNG\\r\\n\\x1a\\n' + ch(b'IHDR', ihdr) + ch(b'IDAT', zlib.compress(scan, 1)) + ch(b'IEND', b''))"`;
const smallAnimGifB64 = Buffer.from(
  '4749463839610b000b00f00000ff00000000ff' + // 11x11 2-color GCT (red, blue)
  '21ff0b4e45545343415045322e300301000000' + // NETSCAPE2.0 loop
  '21f904040a000000' + // frame 1 GCE
  '2c000000000b000b000002168c8fa9cbed0fa39cb4da8bb3debcfb0f86e24896e68900' + // frame 1 (11x11 red)
  '21f904040a000000' + // frame 2 GCE
  '2c000000000b000b000002168c8fa9cbed0fa39cb4da8bb3debcfb0f86e24896e68900' + // frame 2
  '3b',
  'hex',
).toString('base64');
const writeSmallAnimGif = (name: string) =>
  `python3 -c "import base64; open('${name}','wb').write(base64.b64decode('${smallAnimGifB64}'))"`;
const visionModel = { models: [{ model: 'm1', capabilities: { vision: true } }] };
const imgBlock = { type: 'image', source: { type: 'base64', media_type: 'image/png', data: png16 } };
const taggedPngBase64 = (tag: string) => {
  const raw = Buffer.from(png16, 'base64');
  const body = Buffer.from(`tEXtk\0${tag}`, 'ascii');
  const chunk = Buffer.alloc(4 + body.length + 4);
  chunk.writeUInt32BE(body.length - 4, 0);
  body.copy(chunk, 4);
  chunk.writeUInt32BE(Bun.hash.crc32(body) >>> 0, 4 + body.length);
  return Buffer.concat([raw.subarray(0, raw.length - 12), chunk, raw.subarray(raw.length - 12)]).toString('base64');
};
const taggedImg = (i: number) => ({ type: 'image', source: { type: 'base64', media_type: 'image/png', data: taggedPngBase64(`img-${i}`) } });
const taggedImgs = (n: number, from = 0) => Array.from({ length: n }, (_, i) => taggedImg(from + i));
const exactLimitImgBlock = { type: 'image', source: { type: 'base64', media_type: 'image/png', data: sizedPngBase64(imageMaxRawBytes) } };
const event = (o: object) => `data: ${JSON.stringify(o)}\n\n`;
const piece = (index: number, id: string | undefined, name: string | undefined, args: string) => chat.delta({ tool_calls: [{ index, id, function: { name, arguments: args } }] });
/** Goes on with another provider after an answer with reasoning. */
const switched = (name: string, provider: object, first: string, other: object, second: Reply): Scenario => ({
  name, provider: { ...provider }, other: { ...other }, args: ['-p', 'first', '--session-id', sessionId], replies: [{ body: first }, second],
  then: [['-p', 'second', '--resume', sessionId, '-m', `${name}-other/m1`]], exit: 0, requests: 2,
});
/** Settings with one group of hooks per event. */
const hooks = (events: Record<string, object[]>) => ({ hooks: Object.fromEntries(Object.entries(events).map(([e, list]) => [e, [{ hooks: list }]])) });
const sh = (command: string) => ({ type: 'command', command });
/** A hook that prints JSON. */
const json = (o: object) => sh(`echo '${JSON.stringify(o)}'`);
const out = (hookEventName: string, fields: object, more: object = {}) => json({ ...more, hookSpecificOutput: { hookEventName, ...fields } });
const hooked = ['-p', 'hi', '--include-hook-events'];
/** `tests/fixtures/mcp/server.py` with these options. */
const fake = (...words: string[]) => ({ command: 'python3', args: ['<fixtures>/mcp/server.py', ...words] });
const eager = { mcp: { lazyLoad: false } };
const md = (front: string, body: string) => `---\n${front}\n---\n${body}\n`;
const skillFiles = {
  '.qoder/skills/release/SKILL.md': md('description: Prepare a release\nwhen-to-use: The user asks to cut a release\narguments:\n  - name: version\nallowed-tools: Read, Bash(git tag *)', 'Release $version. Args: $ARGUMENTS. Dir ${QODER_SKILL_DIR}, ${QODER_CONFIG_DIR} !`echo now` $7'),
  '.qoder/skills/plain/SKILL.md': md('name: Plain One\ndescription: plain', 'Just do it.'),
  '~/.qoder/skills/plain/SKILL.md': md('description: user: plain', 'User version in ~/${QODER_USER_CONFIG_DIR}.'),
  '.qoder/commands/git/commit.md': '# Make a commit\ntext',
  '.qoder/skills/scoped/SKILL.md': md('description: for ts\npaths: "src/**/*.ts"', 'TS'),
  '.agents/skills/category/deep/SKILL.md': md(`description: ${'long text '.repeat(60)}`, 'Deep'),
  '.qoder/skills/hidden/SKILL.md': md('description: hidden\ndisable-model-invocation: true', 'hidden body'),
  '.qoder/skills/over/SKILL.md': md('description: name only', 'over body'),
  '.qoder/skills/offed/SKILL.md': md('description: off', 'off body'),
  '.qoder/skills/denied/SKILL.md': md('description: denied', 'x !`npm publish` y'),
  '.qoder/skills/tool/SKILL.md': md('description: needs tools\nallowed-tools: Bash(echo *)\nhooks:\n  PostToolUse:\n    - matcher: Bash\n      hooks:\n        - type: command\n          command: echo from-skill-hook', 'tool body'),
  'src/a.ts': 'x\n',
};
const commits ='for i in 1 2 3 4 5 6 7; do echo $i > a; git add a; git commit -qm "commit $i"; done';

/** A call of the Agent tool that waits for the agent. */
const agent = (prompt: string, more: object = {}): [string, object] => ['Agent', { description: `About ${prompt}`, prompt, run_in_background: false, ...more }];
/** One that runs in the background. */
const later = (prompt: string, more: object = {}): [string, object] => ['Agent', { description: `About ${prompt}`, prompt, ...more }];
const send = (to: string, message: string): [string, object] => ['SendMessage', { to, summary: 'a word', message }];
const isolated = { isolation: 'worktree' };
/** What the agent of the skill `apart` gets. */
const apart = (body: string) => `Base directory for this skill: <ws>/.qoder/skills/apart\n\n${body}`;
const pause = (seconds: number): [string, object] => ['Bash', { command: `sleep ${seconds}`, description: 'Wait' }];
/** QC has SendMessage only then. */
const teams = { QODER_AGENT_TEAMS: '1' };
const ceiling = { QODERCLI_PRINT_BG_WAIT_CEILING_MS: '1500' };
/** Thinks, says something and calls tools. */
const talk = (text: string, ...list: [string, object][]): Reply => ({ body: chat.thinking(`about ${text}`) + chat.text(text) + use(...list).body });
const many = (n: number, f: (i: number) => [string, object]) => Array.from({ length: n }, (_, i) => f(i));

export const scenarios: Scenario[] = [
  { name: 'chat-text', args: ['-p', 'hi'], format: 'text', replies: [hello], exit: 0 },
  { name: 'chat-text-json', args: ['-p', 'hi'], format: 'json', replies: [hello], exit: 0 },
  { name: 'chat-text-stream', args: ['-p', 'hi'], replies: [hello], exit: 0 },
  { name: 'chat-partial', args: ['-p', 'hi', '--include-partial-messages'], replies: [{ body: chat.thinking('hmm') + chat.text('hel') + chat.text('lo') + chat.end() }], exit: 0 },
  { name: 'chat-partial-tool', args: ['-p', 'hi', '--include-partial-messages'], replies: [nope, hello], exit: 0 },
  { name: 'chat-expose-usage', args: ['-p', 'hi'], env: { QODER_EXPOSE_TOKEN_USAGE: '1' }, replies: [nope, hello], exit: 0 },
  { name: 'chat-tool-missing', args: ['-p', 'hi'], replies: [nope, hello], exit: 0, requests: 2 },
  { name: 'chat-tool-bad-json', args: ['-p', 'hi'], replies: [{ body: chat.tool(0, 'call_1', 'Nope', '{"file_path":') + chat.end('tool_calls') }, hello], exit: 0 },
  { name: 'chat-tools-two', args: ['-p', 'hi'], replies: [{ body: chat.tool(0, 'call_1', 'Nope', '{}') + chat.tool(1, 'call_2', 'Nada', '{"b":[1,2.5,null]}') + chat.end('tool_calls') }, hello], exit: 0 },
  { name: 'chat-thinking-replay', args: ['-p', 'hi'], replies: [{ body: chat.thinking('hmm') + chat.tool(0, 'call_1', 'Nope', '{}') + chat.end('tool_calls') }, hello], exit: 0 },
  { name: 'chat-error-finish', args: ['-p', 'hi'], replies: [{ body: chat.delta({ content: 'bad thing' }) + chat.end('error_finish') }], exit: 1 },
  { name: 'chat-preferences', args: ['-p', 'hi', '--max-output-tokens', '1000'], replies: [hello], exit: 0,
    provider: { models: [{ model: 'm1', capabilities: { cacheControl: true, thinking: { modes: ['enabled'], supportsEffort: true } } }] },
    settings: { model: { preferences: { 'chat-preferences/m1': { reasoning: { effort: 'high', preserve: true }, temperature: 0.5, topP: 0.9, topK: 40, stop: ['END'], maxTokens: 2000 } } } } },
  { name: 'chat-effort-flag', args: ['-p', 'hi', '--reasoning-effort', 'low'], replies: [hello], exit: 0,
    provider: { models: [{ model: 'm1', capabilities: { thinking: { modes: ['enabled'], supportsEffort: true } } }] } },
  { name: 'chat-budget-flag', args: ['-p', 'hi', '--thinking-budget', '2048'], replies: [hello], exit: 0,
    provider: { models: [{ model: 'm1', capabilities: { thinking: { modes: ['enabled'], supportsEffort: true } } }] } },
  { name: 'alibaba-text', args: ['-p', 'hi'], provider: { type: 'alibaba', models: undefined, model: 'qwen3.8-max' }, model: 'qwen3.8-max', replies: [hello], exit: 0 },
  { name: 'messages-thinking', args: ['-p', 'hi'], provider: thinkingClaude, replies: [{ body: messages.start() + messages.thinking(0, 'hmm', 'sig') + messages.text(1, 'hello') + messages.end() }], exit: 0 },
  { name: 'messages-tool', args: ['-p', 'hi'], provider: claude, replies: [
    { body: messages.start() + messages.thinking(0, 'hmm', 'sig') + messages.text(1, 'let me') + messages.tool(2, 'toolu_1', 'Nope', '{"a":1}') + messages.end('tool_use') },
    { body: messages.start() + messages.text(0, 'hello') + messages.end() }], exit: 0 },
  { name: 'messages-partial', args: ['-p', 'hi', '--include-partial-messages'], provider: claude, replies: [{ body: messages.start() + messages.thinking(0, 'hmm', 'sig') + messages.text(1, 'hello') + messages.end() }], exit: 0 },
  { name: 'messages-cache-1h', args: ['-p', 'hi'], provider: { ...claude, anthropic: { cache: { ttl: '1h' } } }, replies: [{ body: messages.start() + messages.text(0, 'hello') + messages.end() }], exit: 0 },
  { name: 'messages-overloaded', args: ['-p', 'hi'], provider: claude, replies: [
    { body: messages.start() + messages.text(0, 'par') + `event: error\ndata: {"type":"error","error":{"type":"overloaded_error","message":"busy"}}\n\n` },
    { body: messages.start() + messages.text(0, 'hello') + messages.end() }], exit: 0 },
  { name: 'responses-text', args: ['-p', 'hi'], provider: gpt, replies: [{ body: responses.start() + responses.text(0, 'hello') + responses.end() }], exit: 0 },
  { name: 'responses-tool', args: ['-p', 'hi'], provider: gpt, replies: [
    { body: responses.start() + responses.reasoning(0, 'hmm', 'enc') + responses.text(1, 'let me') + responses.tool(2, 'call_1', 'Nope', '{"a":1}') + responses.end() },
    { body: responses.start() + responses.text(0, 'hello') + responses.end() }], exit: 0 },
  { name: 'gemini-text', args: ['-p', 'hi'], provider: google, replies: [{ body: gemini.parts([{ text: 'hel' }]) + gemini.parts([{ text: 'lo' }], 'STOP') }], exit: 0 },
  { name: 'gemini-tool', differs: ['stdout[2].message.content[0].id', 'stdout[3].message.content[0].tool_use_id'], args: ['-p', 'hi'], provider: google, replies: [
    { body: gemini.parts([{ text: 'hmm', thought: true }]) + gemini.parts([{ functionCall: { name: 'Nope', args: { a: 1 } }, thoughtSignature: 'sig' }], 'STOP') },
    { body: gemini.parts([{ text: 'hello' }], 'STOP') }], exit: 0 },
  { name: 'chat-tool-shared-index', args: ['-p', 'hi'], replies: [
    { body: piece(0, 'c1', 'Nope', '') + piece(0, 'c2', 'Nada', '{}') + piece(0, 'c1', undefined, '{"a":') + piece(0, undefined, undefined, '1}') + chat.end('tool_calls') }, hello], exit: 0, requests: 2 },
  { name: 'chat-tool-no-name', args: ['-p', 'hi'], replies: [{ body: piece(0, 'c1', undefined, '{}') + chat.end('tool_calls') }, hello], exit: 0, requests: 2 },
  { name: 'chat-tool-reused-id', args: ['-p', 'hi'], replies: [
    { body: chat.tool(0, 'call_0', 'Nope', '{}') + chat.end('tool_calls') }, { body: chat.tool(0, 'call_0', 'Nada', '{}') + chat.end('tool_calls') }, hello], exit: 0, requests: 3 },
  { name: 'messages-cut-blank', args: ['-p', 'hi'], provider: claude, replies: [{ body: messages.start() + messages.text(0, '\n\n') }, helloClaude], exit: 0, requests: 2 },
  { name: 'responses-nested-error', args: ['-p', 'hi'], provider: gpt, replies: [{ body: event({ type: 'error', error: { code: 'bad_thing', message: 'broken' } }) }], exit: 1, requests: 1 },
  { name: 'gemini-tool-null-args', differs: ['stdout[1].message.content[0].id', 'stdout[2].message.content[0].tool_use_id'], args: ['-p', 'hi'], provider: google, replies: [
    { body: gemini.parts([{ functionCall: { name: 'Nope', args: null } }], 'STOP') }, helloGoogle], exit: 0, requests: 2 },
  { name: 'gemini-stream-error', args: ['-p', 'hi'], provider: google, replies: [{ body: event({ error: { code: 503, message: 'overloaded', status: 'UNAVAILABLE' } }) }, helloGoogle], exit: 0, requests: 2 },
  switched('switch-gemini-messages', google, gemini.parts([{ text: 'hmm', thought: true, thoughtSignature: 'sig' }]) + gemini.parts([{ text: 'yo' }], 'STOP'), thinkingClaude, helloClaude),
  switched('switch-responses-messages', gpt, responses.start() + responses.reasoning(0, 'hmm', 'enc') + responses.text(1, 'yo') + responses.end(), thinkingClaude, helloClaude),
  switched('switch-messages-gemini', thinkingClaude, messages.start() + messages.thinking(0, 'hmm', 'sig') + messages.text(1, 'yo') + messages.end(), google, helloGoogle),
  { name: 'http-401', args: ['-p', 'hi'], replies: [httpError(401, { message: 'bad key testkey', type: 'x' })], exit: 1, requests: 1 },
  { name: 'http-401-text', args: ['-p', 'hi'], format: 'text', replies: [httpError(401, { message: 'bad key testkey' })], exit: 1, requests: 1 },
  { name: 'http-400', args: ['-p', 'hi'], replies: [httpError(400, { message: 'bad request' })], exit: 1, requests: 1 },
  { name: 'http-400-code', args: ['-p', 'hi'], replies: [httpError(400, { message: 'bad request', code: 'weird' })], exit: 1, requests: 1 },
  { name: 'http-500', slow: true, args: ['-p', 'hi'], replies: [httpError(500, { message: 'boom' })], exit: 1, requests: 5 },
  { name: 'http-429-once', args: ['-p', 'hi'], replies: [httpError(429, { message: 'slow down' }, { 'retry-after': '1' }), hello], exit: 0, requests: 2 },
  { name: 'cut-before-output', args: ['-p', 'hi'], replies: [{ body: chat.delta({ role: 'assistant' }) }, { body: chat.delta({ role: 'assistant' }) }, hello], exit: 0, requests: 3 },
  { name: 'cut-after-output', args: ['-p', 'hi'], replies: [cut('one '), cut('two '), cut('three ')], exit: 1, requests: 3 },
  { name: 'cut-then-ok', args: ['-p', 'hi'], replies: [cut('one '), hello], exit: 0, requests: 2 },
  { name: 'cut-mid-tool', args: ['-p', 'hi'], replies: [{ body: chat.text('let me') + chat.tool(0, 'call_1', 'Nope', '{"a"') }, hello], exit: 0, requests: 2 },
  { name: 'cut-partial', args: ['-p', 'hi', '--include-partial-messages'], replies: [cut('one '), hello], exit: 0 },
  { name: 'empty-completion', args: ['-p', 'hi'], replies: [{ body: chat.end() }], exit: 1, requests: 3 },
  { name: 'max-tokens', args: ['-p', 'hi'], replies: [{ body: chat.text('one ') + chat.end('length') }], exit: 1, requests: 2 },
  { name: 'max-tokens-tool', args: ['-p', 'hi'], replies: [{ body: chat.text('one ') + chat.tool(0, 'call_1', 'Nope', '{"a"') + chat.end('length') }, hello], exit: 0, requests: 2 },
  { name: 'max-tokens-thinking', args: ['-p', 'hi'], replies: [{ body: chat.thinking('hmm') + chat.end('length') }, hello], exit: 0, requests: 2 },
  { name: 'max-tokens-fixed', args: ['-p', 'hi', '--max-output-tokens', '100'], replies: [{ body: chat.text('one ') + chat.end('length') }], exit: 1, requests: 2 },
  { name: 'refusal', args: ['-p', 'hi'], replies: [{ body: chat.text('no') + chat.end('content_filter') }], exit: 1 },
  { name: 'max-turns', args: ['-p', 'hi', '--max-turns', '2'], replies: [nope], exit: 1, requests: 2 },
  { name: 'stream-input-two', args: [...streamIn, '--replay-user-messages'], stdin: user('one') + '\n' + user([{ type: 'text', text: 'two' }, 'three']), replies: [hello], exit: 0, requests: 2 },
  { name: 'stream-input-bad', args: streamIn, stdin: user('one') + '{bad\n' + user('two'), replies: [hello], exit: 1 },
  { name: 'stream-input-bad-first', args: streamIn, stdin: '{bad\n', replies: [hello], exit: 1, requests: 0 },
  { name: 'stream-input-skip', args: streamIn, stdin: '[]\n1\n{"type":"x"}\n{"type":"user"}\n' + user('one'), replies: [hello], exit: 0, requests: 1 },
  { name: 'plan-command', args: ['-p', '/plan x'], replies: [hello], exit: 1, requests: 0 },
  { name: 'plan-command-blocks', args: streamIn, stdin: user([{ type: 'text', text: '/plan' }, { type: 'text', text: ' x' }]), replies: [hello], exit: 1, requests: 0 },
  { name: 'empty-input', args: ['-p'], replies: [hello], exit: 42, requests: 0 },
  { name: 'no-model', differs: ['stderr'], args: ['-p', 'hi'], model: null, replies: [hello], exit: 42, requests: 0 },
  { name: 'stdin-plus-prompt', args: ['-p', 'hi'], stdin: 'piped\n', replies: [hello], exit: 0 },
  { name: 'system-prompt-override', args: ['-p', 'hi', '--system-prompt', 'Be brief.', '--append-system-prompt', 'And kind.'], replies: [hello], exit: 0 },
  { name: 'system-prompt-append', args: ['-p', 'hi', '--append-system-prompt', 'And kind.'], replies: [hello], exit: 0 },
  { name: 'system-prompt-empty', args: ['-p', 'hi', '--system-prompt', ''], replies: [hello], exit: 0 },
  { name: 'system-prompt-both', args: ['-p', 'hi', '--system-prompt', 'Be brief.', '--system-prompt-file', 'p.md'], files: { 'p.md': 'From the file.' }, replies: [hello], exit: 0 },
  { name: 'system-prompt-file-cwd', args: ['-p', 'hi', '-w', 'sub', '--system-prompt', '', '--system-prompt-file', 'p.md'], files: { 'p.md': 'Launch.', 'sub/p.md': 'Sub.' }, replies: [hello], exit: 0 },
  { name: 'agents-md', args: ['-p', 'hi'], replies: [hello], exit: 0,
    setup: 'mkdir -p .git',
    files: { '~/.qoder/AGENTS.md': 'user rule\n', 'AGENTS.md': '# Project\n@docs/more.md\n`@docs/not.md`\n', 'docs/more.md': 'more\n', 'docs/not.md': 'not\n', 'AGENTS.local.md': 'local rule\n' } },
  { name: 'agents-md-large', args: ['-p', 'hi'], replies: [hello], exit: 0, setup: 'mkdir -p .git', files: { 'AGENTS.md': 'é123456789\n'.repeat(4000) } },
  { name: 'agents-md-omitted', args: ['-p', 'hi', '-w', 'a/b'], replies: [hello], exit: 0, setup: 'mkdir -p .git',
    files: { 'AGENTS.md': '123456789\n'.repeat(4000), 'a/AGENTS.md': '123456789\n'.repeat(4000), 'a/b/AGENTS.md': 'deep', 'a/b/AGENTS.local.md': 'mine' } },
  { name: 'agents-md-subdir', args: ['-p', 'hi'], setup: 'mkdir -p .git',
    files: { 'AGENTS.md': 'root agents\n', 'other/a.txt': 'other\n', 'sub/AGENTS.md': 'when asked for the sub code, say SUB-99\n', 'sub/file.txt': 'hello\n', 'sub/other.txt': 'world\n' },
    replies: [use(['Read', { file_path: '<ws>/other/a.txt' }]), use(['Read', { file_path: '<ws>/sub/file.txt' }]), use(['Read', { file_path: '<ws>/sub/other.txt' }]), hello], exit: 0, requests: 4 },
  { name: 'agents-md-subdir-levels', args: ['-p', 'hi'], setup: 'mkdir -p .git',
    files: {
      '.qoder/rules/r.md': md('paths: ["a/**"]', 'RULE-A'),
      'a/AGENTS.md': 'LEVEL-A\n@./extra.md\n',
      'a/extra.md': 'EXTRA-A\n',
      'a/AGENTS.local.md': 'LOCAL-A\n',
      'a/b/AGENTS.md': 'LEVEL-B\n',
      'a/b/AGENTS.local.md': 'LOCAL-B\n',
      'a/b/file.txt': 'deep\n',
    },
    replies: [use(['Read', { file_path: '<ws>/a/b/file.txt' }]), hello], exit: 0, requests: 2 },
  { name: 'agents-md-subdir-mention', args: ['-p', 'check @sub/file.txt'], setup: 'mkdir -p .git',
    files: { 'sub/AGENTS.md': 'SUB-MENTION-99\n', 'sub/file.txt': 'hi\n' },
    replies: [hello], exit: 0, requests: 1 },
  { name: 'agents-md-subdir-resume', args: ['-p', 'first', '--session-id', sessionId], setup: 'mkdir -p .git',
    files: { 'sub/AGENTS.md': 'SUB-99\n', 'sub/file.txt': 'one\n', 'sub/other.txt': 'two\n' },
    replies: [use(['Read', { file_path: '<ws>/sub/file.txt' }]), say('one'), use(['Read', { file_path: '<ws>/sub/other.txt' }]), say('two')],
    then: [['-p', 'second', '--resume', sessionId]], exit: 0, requests: 4 },
  { name: 'agents-md-subdir-continue', args: ['-p', 'first', '--session-id', sessionId], setup: 'mkdir -p .git',
    files: { 'sub/AGENTS.md': 'SUB-99\n', 'sub/file.txt': 'one\n', 'sub/other.txt': 'two\n' },
    replies: [use(['Read', { file_path: '<ws>/sub/file.txt' }]), say('one'), use(['Read', { file_path: '<ws>/sub/other.txt' }]), say('two')],
    then: [['-p', 'second', '--continue']], exit: 0, requests: 4 },
  { name: 'agents-md-subdir-compact', unordered: true, differs: [...counts(5), 'request[3].body.messages[3].content', 'request[4].body.messages[3].content', 'request[4].body.messages[5].content'], args: ['-p', 'hi', '--yolo'], provider: small, setup: 'mkdir -p .git',
    files: { 'AGENTS.md': 'ROOT-1\n', 'sub/AGENTS.md': 'SUB-99\n', 'sub/file.txt': 'one\n', b2: 'two\n', b3: 'three\n' },
    replies: [use(['Read', { file_path: '<ws>/sub/file.txt' }]), sized(use(['Read', { file_path: '<ws>/b2' }]), 45_000), say('<summary>SUM</summary>'), use(['Read', { file_path: '<ws>/b3' }]), say('fin')], exit: 0, requests: 5 },
  { name: 'agents-md-subdir-budget', args: ['-p', 'hi', '-w', 'a'], setup: 'mkdir -p .git',
    files: { 'AGENTS.md': 'x'.repeat(24 * 1024), 'a/AGENTS.md': 'y'.repeat(4 * 1024), 'a/b/AGENTS.md': 'z'.repeat(10 * 1024), 'a/b/AGENTS.local.md': 'local-unbudgeted\n', 'a/b/file.txt': 'hi\n' },
    replies: [use(['Read', { file_path: '<ws>/a/b/file.txt' }]), hello], exit: 0, requests: 2 },
  { name: 'agents-md-subdir-add-dir', args: ['-p', 'hi', '--add-dir', '<ws>/../extra'],
    setup: 'mkdir -p .git ../extra/pkg && printf "EXTRA-99\\n" > ../extra/pkg/AGENTS.md && printf "hi\\n" > ../extra/pkg/file.txt',
    replies: [use(['Read', { file_path: '<ws>/../extra/pkg/file.txt' }]), hello], exit: 0, requests: 2 },
  { name: 'agents-md-excludes', args: ['-p', 'hi', '-w', 'pkg', '--settings', JSON.stringify({ agentsMdExcludes: ['<ws>/../AGENTS.md', '**/AGENTS.local.md', '**/rules/skip*.md', '**/sub/AGENTS.md'] })], setup: 'mkdir -p .git',
    files: {
      '~/.qoder/AGENTS.md': 'USER-GLOBAL-KEPT\n',
      '~/.qoder/rules/u.md': 'USER-RULE-KEPT\n',
      'AGENTS.md': 'ROOT-EXCLUDED\n',
      'AGENTS.local.md': 'ROOT-LOCAL-EXCLUDED\n',
      'pkg/AGENTS.md': 'PKG-KEPT\n',
      'pkg/AGENTS.local.md': 'PKG-LOCAL-EXCLUDED\n',
      '.qoder/rules/keep.md': 'PROJ-RULE-KEPT\n',
      '.qoder/rules/skip.md': 'PROJ-RULE-EXCLUDED\n',
      '.qoder/rules/skip-cond.md': md('paths: ["pkg/sub/**"]', 'COND-EXCLUDED'),
      '.qoder/rules/keep-cond.md': md('paths: ["pkg/sub/**"]', 'COND-KEPT'),
      '.qoder/rules/skip-md.md': md('trigger: model_decision\ndescription: excluded decision', 'SKIP-MD'),
      '.qoder/rules/keep-md.md': md('trigger: model_decision\ndescription: kept decision', 'KEEP-MD'),
      'pkg/sub/AGENTS.md': 'SUB-EXCLUDED\n',
      'pkg/sub/nested/AGENTS.md': 'NESTED-KEPT\n',
      'pkg/sub/nested/file.txt': 'hello\n',
    },
    replies: [use(['Read', { file_path: '<ws>/sub/nested/file.txt' }]), hello], exit: 0, requests: 2 },
  { name: 'rules-startup', args: ['-p', 'hi'], replies: [hello], exit: 0, setup: 'mkdir -p .git',
    files: {
      '~/.qoder/AGENTS.md': 'user agents\n',
      '~/.qoder/rules/u.md': 'user rule\n',
      'AGENTS.md': 'project agents\n',
      '.qoder/rules/a.md': 'RULE-55\n',
      '.qoder/rules/nested/c.mdc': md('alwaysApply: true', 'NESTED-MDC'),
      '.qoder/rules/b.md': md('paths: ["src/**"]', 'PATH-66'),
      '.qoder/rules/manual.md': md('trigger: manual', 'MANUAL'),
      '.qoder/rules/model.md': md('trigger: model_decision\ndescription: API conventions', 'MODEL-BODY'),
      'sub/.qoder/rules/ignored.md': 'SUB-IGNORED\n',
    } },
  { name: 'rules-paths', args: ['-p', 'hi'], setup: 'mkdir -p .git',
    files: { '.qoder/rules/b.md': md('paths: ["src/**"]', 'PATH-66'), 'docs/a.txt': 'doc\n', 'src/sum.js': 'export const sum = (a, b) => a + b;\n', 'src/other.js': 'export const x = 1;\n' },
    replies: [use(['Read', { file_path: '<ws>/docs/a.txt' }]), use(['Read', { file_path: '<ws>/src/sum.js' }]), use(['Read', { file_path: '<ws>/src/other.js' }]), hello], exit: 0, requests: 4 },
  { name: 'rules-resume', args: ['-p', 'first', '--session-id', sessionId], setup: 'mkdir -p .git',
    files: { '.qoder/rules/b.md': md('paths: ["src/**"]', 'PATH-66'), 'src/sum.js': 'export const sum = 1;\n', 'src/other.js': 'export const other = 2;\n' },
    replies: [use(['Read', { file_path: '<ws>/src/sum.js' }]), say('one'), use(['Read', { file_path: '<ws>/src/other.js' }]), say('two')],
    then: [['-p', 'second', '--resume', sessionId]], exit: 0, requests: 4 },
  { name: 'rules-compact', unordered: true, differs: [...counts(5), 'request[3].body.messages[3].content', 'request[4].body.messages[3].content', 'request[4].body.messages[5].content'], args: ['-p', 'hi', '--yolo'], provider: small, setup: 'mkdir -p .git',
    files: { '.qoder/rules/a.md': 'RULE-55\n', '.qoder/rules/b.md': md('paths: ["src/**"]', 'PATH-66'), 'src/sum.js': 'one\n', b2: 'two\n', b3: 'three\n' },
    replies: [use(['Read', { file_path: '<ws>/src/sum.js' }]), sized(use(['Read', { file_path: '<ws>/b2' }]), 45_000), say('<summary>SUM</summary>'), use(['Read', { file_path: '<ws>/b3' }]), say('fin')], exit: 0, requests: 5 },
  { name: 'git-dirty', args: ['-p', 'hi'], replies: [hello], exit: 0, setup: git(`${commits}; git checkout -qb feat/x; echo x >> a; echo s > st; git add st; echo n > new.txt`) },
  { name: 'git-empty', args: ['-p', 'hi'], replies: [hello], exit: 0, setup: git('true') },
  { name: 'git-detached', args: ['-p', 'hi'], replies: [hello], exit: 0, setup: git(`${commits}; git checkout -q --detach HEAD~2`) },
  { name: 'git-filter', args: ['-p', 'hi'], replies: [hello], exit: 0, setup: git(`${commits}; git config filter.x.clean 'touch ran'; echo '* filter=x' > .gitattributes`) },
  { name: 'git-hang', slow: true, args: ['-p', 'hi'], replies: [hello], exit: 0, setup: `mkdir -p .git ../bin && printf '#!/bin/sh\\nexec sleep 60\\n' > ../bin/git && chmod +x ../bin/git` },
  { name: 'settings-project', args: ['-p', 'hi'], model: null, replies: [hello], exit: 0,
    provider: { models: [{ model: 'm1' }, { model: 'm2' }, { model: 'm3' }, { model: 'm4' }] },
    settings: { model: { name: 'settings-project/m1' } },
    files: { '.qoder/settings.json': '{\n// comment\n"model":{"name":"settings-project/m2",},}' } },
  { name: 'settings-local', args: ['-p', 'hi'], model: null, replies: [hello], exit: 0,
    provider: { models: [{ model: 'm1' }, { model: 'm2' }, { model: 'm3' }] },
    settings: { model: { name: 'settings-local/m1' } },
    files: { '.qoder/settings.json': '{"model":{"name":"settings-local/m2"}}', '.qoder/settings.local.json': '\uFEFF{"model":{"name":"settings-local/m3"}}' } },
  { name: 'dotenv-model', args: ['-p', 'hi'], model: null, replies: [hello], exit: 0, files: { '.qoder/.env': 'QODER_MODEL=dotenv-model/m1\n', '~/.qoder/.env': 'QODER_MODEL=dotenv-model/zz\n' } },
  { name: 'dotenv-grammar', args: ['-p', 'hi'], model: null, replies: [hello], exit: 0, provider: { models: [{ model: 'one' }, { model: 'm1' }] },
    files: { '.qoder/.env': '\uFEFFQODER_MODEL: dotenv-grammar/one # c\r\nA="open\r\nB="shut"\r\n' } },
  { name: 'dotenv-open-quote', args: ['-p', 'hi'], model: null, replies: [hello], exit: 0, files: { '.qoder/.env': "A='it\nQODER_MODEL='dotenv-open-quote/m1'\n" } },
  { name: 'settings-variables', args: ['-p', 'hi'], model: null, replies: [hello], exit: 0, env: { M: 'm1', 'A-B': 'variables' }, settings: { model: { name: 'settings-${A-B}/$M' } } },
  { name: 'settings-variables-project', args: ['-p', 'hi'], model: null, replies: [hello], exit: 0, env: { M: 'm1' }, files: { '.qoder/settings.json': '{"model":{"name":"settings-variables-project/${M}"}}' } },
  { name: 'conn-refused', slow: true, differs: ['stdout[1].message.content[0].text', 'stdout[2].errors[0]'], args: ['-p', 'hi'], provider: { baseUrl: 'http://127.0.0.1:1' }, replies: [hello], exit: 1, requests: 0 },
  { name: 'first-payload-timeout', slow: true, args: ['-p', 'hi'], provider: { firstPayloadTimeoutMs: 300 }, replies: [{ body: '', hang: true }], exit: 1, requests: 5 },
  { name: 'stream-idle', args: ['-p', 'hi'], provider: { streamIdleTimeoutMs: 300 }, replies: [{ body: chat.text('one '), hang: true }, hello], exit: 0, requests: 2 },
  { name: 'stream-idle-repeated', args: ['-p', 'hi'], provider: { streamIdleTimeoutMs: 300 }, replies: [{ body: chat.text('one '), hang: true }], exit: 1, requests: 3 },
  { name: 'stream-idle-before-output', args: ['-p', 'hi'], provider: { streamIdleTimeoutMs: 300 }, replies: [{ body: chat.delta({ role: 'assistant' }), hang: true }, hello], exit: 0, requests: 2 },
  { name: 'cut-mid-line', args: ['-p', 'hi'], replies: [{ body: chat.text('one ') + 'data: {"id":"chatcmpl-1","cho' }, hello], exit: 0, requests: 2 },
  { name: 'cut-mid-line-before-output', args: ['-p', 'hi'], replies: [{ body: 'data: {"id":"chatcmpl-1","cho' }, hello], exit: 0, requests: 2 },
  { name: 'sse-empty-data', args: ['-p', 'hi'], replies: [{ body: 'data:\n\n' + hello.body }], exit: 0, requests: 1 },
  { name: 'gemini-done', args: ['-p', 'hi'], provider: google, replies: [{ body: gemini.parts([{ text: 'lo' }], 'STOP') + 'data: [DONE]\n\n' }], exit: 0, requests: 1 },
  { name: 'bad-sse-json', args: ['-p', 'hi'], replies: [{ body: 'data: {bad\n\n' }], exit: 1 },
  { name: 'http-404', args: ['-p', 'hi'], replies: [httpError(404, { message: 'no such model' })], exit: 1, requests: 1 },
  { name: 'http-502-html', args: ['-p', 'hi'], replies: [{ status: 502, body: '<html>bad gateway</html>' }, hello], exit: 0, requests: 2 },
  { name: 'http-413', args: ['-p', 'hi'], replies: [httpError(413, { message: 'too big' })], exit: 1 },
  { name: 'chat-tool-autoclose', args: ['-p', 'hi', '--include-partial-messages'], replies: [{ body: chat.tool(0, 'call_1', 'Nope', '{"a":[1') + chat.end('tool_calls') }, hello], exit: 0 },
  { name: 'effort-unsupported', args: ['-p', 'hi', '--reasoning-effort', 'high'], replies: [hello], exit: 0 },
  { name: 'effort-invalid', differs: ['stderr'], args: ['-p', 'hi', '--reasoning-effort', 'zzz'], replies: [hello], exit: 1 },
  { name: 'max-tokens-16k', args: ['-p', 'hi', '--max-output-tokens', '16k'], replies: [{ body: chat.text('one ') + chat.end('length') }], exit: 1, requests: 1 },
  { name: 'settings-flag', args: ['-p', 'hi', '--settings', '{"output":{"format":"json"}}'], format: 'settings', replies: [hello], exit: 0 },
  { name: 'slash-unknown', args: ['-p', '/foo bar'], replies: [hello], exit: 0 },
  { name: 'slash-path', args: ['-p', '/usr/bin is a dir'], replies: [hello], exit: 0 },
  { name: 'stream-input-image', args: streamIn, stdin: user([{ type: 'audio' }]), replies: [hello], exit: 42, requests: 0 },
  { name: 'cut-thinking-only', args: ['-p', 'hi'], replies: [{ body: chat.thinking('hmm') }], exit: 1 },
  { name: 'cut-complete-tool', differs: ['stdout', 'request'], args: ['-p', 'hi'], provider: claude, replies: [{ body: messages.start() + messages.tool(0, 'toolu_1', 'Nope', '{"a":1}') }, { body: messages.start() + messages.text(0, 'hello') + messages.end() }], exit: 0 },
  { name: 'sigint', args: ['-p', 'hi'], replies: [{ body: chat.text('partial'), hang: true }], signal: 'SIGINT', exit: 130 },
  { name: 'sigterm', args: ['-p', 'hi'], replies: [{ body: chat.text('partial'), hang: true }], signal: 'SIGTERM', exit: 143 },
  { name: 'sighup', args: ['-p', 'hi'], replies: [{ body: chat.text('partial'), hang: true }], signal: 'SIGHUP', exit: 129 },
  { name: 'sigint-early', args: ['-p', 'hi'], replies: [{ body: '', hang: true }], signal: 'SIGINT', exit: 130 },
  { name: 'sighup-early', args: ['-p', 'hi'], replies: [{ body: '', hang: true }], signal: 'SIGHUP', exit: 129 },
  { name: 'sighup-json', args: ['-p', 'hi'], format: 'json', replies: [{ body: chat.text('partial'), hang: true }], signal: 'SIGHUP', exit: 129 },
  { name: 'sighup-text', args: ['-p', 'hi'], format: 'text', replies: [{ body: chat.text('partial'), hang: true }], signal: 'SIGHUP', exit: 129 },
  { name: 'sighup-hook', unordered: true, args: hooked, settings: hooks({ SessionEnd: [sh('cat')] }), replies: [{ body: chat.text('partial'), hang: true }], signal: 'SIGHUP', exit: 129 },
  { name: 'bad-option', args: ['-p', 'hi', '--nope'], replies: [hello], exit: 1, requests: 0 },
  { name: 'bad-flag-value', args: ['-p', 'hi', '--yolo=false'], replies: [hello], exit: 1, requests: 0 },
  { name: 'bad-cwd', differs: ['stderr'], args: ['-p', 'hi', '-w', 'nope'], replies: [hello], exit: 42, requests: 0 },
  { name: 'bad-format', args: ['-p', 'hi', '-o', 'xml'], replies: [hello], exit: 1, requests: 0 },
  { name: 'bad-mode', args: ['-p', 'hi', '--permission-mode', 'zzz'], replies: [hello], exit: 1, requests: 0 },
  { name: 'bad-max-turns', args: ['-p', 'hi', '--max-turns', 'x'], replies: [hello], exit: 1, requests: 0 },
  { name: 'bad-settings-json', args: ['-p', 'hi', '--settings', '{bad}'], replies: [hello], exit: 1, requests: 0, differs: ['stderr'] },
  { name: 'bad-settings-file', args: ['-p', 'hi', '--settings', 'missing.json'], replies: [hello], exit: 1, requests: 0 },
  { name: 'bad-partial-format', args: ['-p', 'hi', '--include-partial-messages'], format: 'text', replies: [hello], exit: 1, requests: 0 },
  { name: 'bad-stream-input-format', args: streamIn, format: 'json', stdin: user('one'), replies: [hello], exit: 1, requests: 0 },
  { name: 'both-prompts', args: ['-p', 'hi', '--prompt', 'yo'], replies: [hello], exit: 1, requests: 0 },
  // ---- tools
  { name: 'read-basic', args: ['-p', 'hi'], files: { 'a.txt': 'one\ntwo\n', 'b/c.txt': 'x' }, replies: [use(['Read', { file_path: 'a.txt' }]), use(['Read', { file_path: '<ws>/a.txt' }], ['Read', { file_path: '<ws>/b/c.txt' }]), hello], exit: 0 },
  { name: 'read-paging', args: ['-p', 'hi'], files: { 'long.txt': 'line é\n'.repeat(2500), 'empty.txt': '' }, replies: [
    use(['Read', { file_path: '<ws>/long.txt' }]), use(['Read', { file_path: '<ws>/long.txt', offset: 2499 }]), use(['Read', { file_path: '<ws>/long.txt', offset: 3, limit: 2 }]),
    use(['Read', { file_path: '<ws>/long.txt', offset: 9999 }]), use(['Read', { file_path: '<ws>/empty.txt' }]), hello], exit: 0 },
  { name: 'read-missing', args: ['-p', 'hi'], files: { 'src/main.ts': 'x' }, replies: [use(['Read', { file_path: '<ws>/main.ts' }]), use(['Read', { file_path: '<ws>/src/main.js' }]), use(['Read', { file_path: '<ws>/src' }]), use(['Read', {}]), use(['Read', { file_path: 1 }]), hello], exit: 0 },
  { name: 'write-edit', args: ['-p', 'hi', '--yolo'], files: { 'old.txt': 'a\nb\na\n' }, replies: [
    use(['Write', { file_path: '<ws>/new/n.txt', content: 'one\ntwo\n' }]), use(['Write', { file_path: '<ws>/old.txt', content: 'z' }]), use(['Read', { file_path: '<ws>/old.txt' }]),
    use(['Edit', { file_path: '<ws>/old.txt', old_string: 'a', new_string: 'c' }]), use(['Edit', { file_path: '<ws>/old.txt', old_string: 'b', new_string: 'B' }]),
    use(['Edit', { file_path: '<ws>/old.txt', old_string: 'a', new_string: 'c', replace_all: true }]), use(['Edit', { file_path: '<ws>/old.txt', old_string: 'nothing', new_string: 'c' }]),
    use(['Edit', { file_path: '<ws>/none.txt', old_string: 'x', new_string: 'y' }]), use(['Write', { file_path: '<ws>/old.txt', content: 'all new\n' }]), hello], exit: 0 },
  { name: 'search', args: ['-p', 'hi'], files: { 'a.ts': 'const x = 1;\nlet y;\n', 'sub/b.ts': 'const z = 2;\n', 'c.md': 'const\n' }, replies: [
    // One match: QC lists files in the order its threads finish.
    use(['Grep', { pattern: 'const x' , type: 'ts', output_mode: 'content', '-n': true }]), use(['Grep', { pattern: 'const', output_mode: 'count', glob: 'sub/*' }]), use(['Grep', { pattern: 'none' }]), use(['Glob', { pattern: 'sub/*.ts' }]), use(['Glob', { pattern: '*.zz' }]), hello], exit: 0 },
  { name: 'glob-prefix-and-trimmed-path', args: ['-p', 'hi'],
    settings: { permissions: { deny: ['Read(secret/**)'] } },
    files: {
      'src/tools/a.ts': 'a\n',
      'src/tools/sub/b.ts': 'b\n',
      'real/sub/top.ts': 't\n',
      'real/sub/real/sub/nested.ts': 'n\n',
      'sym/sub/ok.ts': 'ok\n',
      'link_target/x.ts': 'x\n',
      'secret/hidden.ts': 's\n',
    },
    setup: 'ln -s ../../link_target sym/sub/sub',
    replies: [
      use(['Glob', { pattern: 'src/tools/*.ts', path: 'src/tools' }]),
      use(['Glob', { pattern: 'real/sub/*.ts', path: 'real/sub' }]),
      use(['Glob', { pattern: 'sub/*.ts', path: 'sym/sub' }]),
      use(['Glob', { pattern: 'a.ts', path: '  src/tools  ' }]),
      use(['Glob', { pattern: 'a.ts', path: '\u00A0src/tools\u00A0' }]),
      use(['Glob', { pattern: 'a.ts', path: '\u3000src/tools\u3000' }]),
      use(['Glob', { pattern: 'src/tools/a.ts', path: '   ' }]),
      use(['Glob', { pattern: 'src/tools/a.ts', path: '\u00A0\u3000' }]),
      use(['Glob', { pattern: '*.ts', path: '  secret  ' }]),
      use(['Glob', { pattern: '*.ts', path: '\u00A0secret\u00A0' }]),
      hello,
    ], exit: 0, requests: 11 },
  { name: 'grep-trimmed-path', args: ['-p', 'hi'],
    settings: { permissions: { deny: ['Read(secret/**)'] } },
    files: {
      'src/tools/a.ts': 'const needle = 1;\n',
      'secret/a.ts': 'const secret_needle = 1;\n',
    },
    replies: [
      use(['Grep', { pattern: 'needle', path: '  src/tools  ' }]),
      use(['Grep', { pattern: 'needle', path: '\u00A0src/tools\u00A0' }]),
      use(['Grep', { pattern: 'needle', path: '  src/tools/a.ts  ', output_mode: 'content' }]),
      use(['Grep', { pattern: 'needle', path: '\u3000src/tools/a.ts\u3000', output_mode: 'content' }]),
      use(['Grep', { pattern: 'const needle', path: '   ' }]),
      use(['Grep', { pattern: 'const needle', path: '\u00A0\u3000' }]),
      use(['Grep', { pattern: 'secret_needle', path: '  secret  ' }]),
      use(['Grep', { pattern: 'secret_needle', path: '\u00A0secret\u00A0' }]),
      use(['Grep', { pattern: 'needle', path: '  /nonexistent-zoder-dir  ' }]),
      hello,
    ], exit: 0, requests: 10 },
  { name: 'grep-newline-classes', args: ['-p', 'hi'], files: { 'sample.txt': 'foo bar\nfoo\nbar\n foo\n\\nlit\na\tb\n' }, replies: [
    use(['Grep', { pattern: 'foo[^\\n]*bar', output_mode: 'content' }]),
    use(['Grep', { pattern: '[\\n ]foo', output_mode: 'content' }]),
    use(['Grep', { pattern: '[\\x09-\\x0b]', output_mode: 'content' }]),
    use(['Grep', { pattern: 'foo\\s+bar', output_mode: 'content' }]),
    use(['Grep', { pattern: 'foo\\W+bar', output_mode: 'content' }]),
    use(['Grep', { pattern: 'foo[^x]*bar', output_mode: 'content' }]),
    use(['Grep', { pattern: '\\\\n', output_mode: 'content' }]),
    use(['Grep', { pattern: 'foo|[\\n ]', output_mode: 'content' }]),
    use(['Grep', { pattern: 'foo\\nbar', output_mode: 'content' }]),
    use(['Grep', { pattern: '\\x0a', output_mode: 'content' }]),
    use(['Grep', { pattern: '\\u{a}', output_mode: 'content' }]),
    use(['Grep', { pattern: '[\\n]', output_mode: 'content' }]),
    use(['Grep', { pattern: 'foo|\\n', output_mode: 'content' }]),
    use(['Grep', { pattern: '[\\n', output_mode: 'content' }]),
    use(['Grep', { pattern: 'foo\\nbar', output_mode: 'content', multiline: true }]),
    use(['Grep', { pattern: '[\\n]bar', output_mode: 'content', multiline: true }]),
    hello], exit: 0 },
  { name: 'grep-cr', args: ['-p', 'hi'], files: {
    'only/crlf.txt': 'one\r\nfoo\r\nbar\r\ntwo\r\n',
    'only/lf.txt': 'one\nfoo\nbar\ntwo\n',
    'mixed.txt': 'one\nfoo\r\nbar\ntwo\r\n',
    'lone_cr.txt': 'one\nfoo\rbar\nbaz\r',
  }, replies: [
    // `only/` has one CRLF file and one LF file, so CR patterns match a single file deterministically.
    use(['Grep', { pattern: '\\r$', path: 'only' }]),
    use(['Grep', { pattern: '\\r$', path: 'only', output_mode: 'count' }]),
    use(['Grep', { pattern: '\\r$', path: 'only', output_mode: 'content' }]),
    use(['Grep', { pattern: '\\r$', path: 'only', output_mode: 'content', '-C': 1 }]),
    use(['Grep', { pattern: '\\r$', path: 'only', output_mode: 'content', '-o': true }]),
    use(['Grep', { pattern: 'foo\\r', path: 'only' }]),
    use(['Grep', { pattern: 'foo\\r', path: 'only', output_mode: 'count' }]),
    use(['Grep', { pattern: 'foo\\r', path: 'only', output_mode: 'content', '-C': 1 }]),
    use(['Grep', { pattern: 'foo\\r', path: 'only', output_mode: 'content', '-o': true }]),
    use(['Grep', { pattern: '[\\r]', path: 'only', output_mode: 'count' }]),
    use(['Grep', { pattern: '[\\r]', path: 'only', output_mode: 'content', '-o': true }]),
    use(['Grep', { pattern: '\\x0d', path: 'only' }]),
    // LF-only file returns no matches for CR patterns; CRLF file still matches non-CR patterns without CR in output.
    use(['Grep', { pattern: '\\r$', path: 'only/lf.txt' }]),
    use(['Grep', { pattern: 'foo$', path: 'only', glob: 'crlf.txt', output_mode: 'content', '-C': 1 }]),
    use(['Grep', { pattern: 'foo$', path: 'only', glob: 'crlf.txt', output_mode: 'content', '-o': true }]),
    use(['Grep', { pattern: '[\\r ]', path: 'only', glob: 'crlf.txt', output_mode: 'content' }]),
    use(['Grep', { pattern: '(?s)foo.', path: 'only', glob: 'crlf.txt', output_mode: 'content' }]),
    // Mixed LF/CRLF file across single-line and multiline modes.
    use(['Grep', { pattern: '\\r$', glob: 'mixed.txt', output_mode: 'content', '-C': 1 }]),
    use(['Grep', { pattern: '\\r$', glob: 'mixed.txt', output_mode: 'content', '-o': true }]),
    use(['Grep', { pattern: '[\\r]', glob: 'mixed.txt', output_mode: 'count' }]),
    use(['Grep', { pattern: 'foo$', glob: 'mixed.txt', output_mode: 'content' }]),
    use(['Grep', { pattern: 'foo\\r\\nbar', glob: 'mixed.txt', output_mode: 'content', '-C': 1, multiline: true }]),
    use(['Grep', { pattern: 'foo\\r\\nbar', glob: 'mixed.txt', output_mode: 'content', '-o': true, multiline: true }]),
    use(['Grep', { pattern: 'foo\\r\\nbar', glob: 'mixed.txt', output_mode: 'count', multiline: true }]),
    // Lone CR file: internal CR and EOF CR.
    use(['Grep', { pattern: '\\r$', glob: 'lone_cr.txt', output_mode: 'content', '-C': 1 }]),
    use(['Grep', { pattern: '\\r$', glob: 'lone_cr.txt', output_mode: 'content', '-o': true }]),
    use(['Grep', { pattern: 'foo\\rbar', glob: 'lone_cr.txt', output_mode: 'content', '-o': true }]),
    use(['Grep', { pattern: '[\\r]', glob: 'lone_cr.txt', output_mode: 'count' }]),
    use(['Grep', { pattern: 'foo$', glob: 'lone_cr.txt', output_mode: 'content', '-o': true }]),
    use(['Grep', { pattern: '^bar', glob: 'lone_cr.txt', output_mode: 'content', '-o': true }]),
    use(['Grep', { pattern: '\\r$', glob: 'lone_cr.txt', output_mode: 'content', multiline: true }]),
    use(['Grep', { pattern: '\\r$', path: 'only', output_mode: 'count', multiline: true }]),
    // Patterns that require `\n` stay rejected in single-line mode; `[\r\n]\r` retries without `--crlf`.
    use(['Grep', { pattern: '[\\r\\n]', path: 'only', output_mode: 'content' }]),
    use(['Grep', { pattern: '[\\r\\n]\\r', path: 'only', output_mode: 'content' }]),
    use(['Grep', { pattern: 'foo\\r\\nbar', path: 'only', output_mode: 'content' }]),
    hello], exit: 0 },
  { name: 'grep-binary-nul', args: ['-p', 'hi'], setup: `python3 -c '
import os
def make_nul(prefix, pos, suffix):
    body = bytearray(prefix)
    while len(body) < pos:
        rem = pos - len(body)
        if rem >= 80:
            body.extend(b"a" * 79 + b"\\n")
        else:
            body.extend(b"a" * rem)
    body.append(0)
    body.extend(suffix)
    return bytes(body)

os.makedirs("boundary", exist_ok=True)
open("boundary/before.txt", "wb").write(make_nul(b"needle\\n", 65535, b"\\nneedle_after\\n"))
open("boundary/at.txt", "wb").write(make_nul(b"needle\\n", 65536, b"\\nneedle_after\\n"))
open("boundary/eof_before.txt", "wb").write(make_nul(b"needle\\n", 65535, b""))
open("boundary/eof_at.txt", "wb").write(make_nul(b"needle\\n", 65536, b""))
open("boundary/real.bin", "wb").write(b"\\x00needle\\n" + b"\\x00" * 1024)

os.makedirs("bom", exist_ok=True)
open("bom/before.txt", "wb").write(b"\\xef\\xbb\\xbf" + make_nul(b"needle\\n", 65535, b"\\nneedle_after\\n"))
open("bom/at.txt", "wb").write(b"\\xef\\xbb\\xbf" + make_nul(b"needle\\n", 65536, b"\\nneedle_after\\n"))

os.makedirs("ml", exist_ok=True)
ml = bytearray(b"START\\nEND\\n")
ml.extend((b"a" * 99 + b"\\n") * 999)
ml.extend(b"PRE_NUL\\n")
ml.extend(b"x" * (100000 - len(ml)))
ml.extend(b"\\x00ON_NUL\\nAFTER1\\nAFTER2\\n")
open("ml/late.txt", "wb").write(ml)
open("ml/early.txt", "wb").write(b"START\\nEND\\n\\x00AFTER1\\nAFTER2\\n")
open("ml/exp.txt", "wb").write(b"aaa\\x00bbb\\nccc\\nddd\\n")

os.makedirs("u16", exist_ok=True)
open("u16/le.txt", "wb").write(("needle\\n" + ("a" * 79 + "\\n") * 500).encode("utf-16"))
open("u16/be.txt", "wb").write(b"\\xfe\\xff" + "needle\\n".encode("utf-16-be"))
'`, replies: [
    // Walked boundary: NUL at 65535 is skipped; NUL at 65536 reports matches before NUL + binary note.
    use(['Grep', { pattern: 'needle', path: 'boundary', glob: 'before.txt', output_mode: 'content' }]),
    use(['Grep', { pattern: 'needle', path: 'boundary', glob: 'at.txt', output_mode: 'content' }]),
    use(['Grep', { pattern: 'needle', path: 'boundary', glob: 'at.txt', output_mode: 'content', '-n': false }]),
    use(['Grep', { pattern: 'needle', path: 'boundary', glob: 'at.txt', output_mode: 'content', '-C': 1 }]),
    use(['Grep', { pattern: 'needle', path: 'boundary', glob: 'at.txt', output_mode: 'content', '-o': true }]),
    use(['Grep', { pattern: 'needle', path: 'boundary', glob: 'at.txt', output_mode: 'files_with_matches' }]),
    use(['Grep', { pattern: 'needle', path: 'boundary', glob: 'at.txt', output_mode: 'count' }]),
    // NUL at EOF before vs at 64 KiB boundary, and real binary file stays skipped.
    use(['Grep', { pattern: 'needle', path: 'boundary', glob: 'eof_before.txt', output_mode: 'content' }]),
    use(['Grep', { pattern: 'needle', path: 'boundary', glob: 'eof_at.txt', output_mode: 'content' }]),
    use(['Grep', { pattern: 'needle', path: 'boundary', glob: 'real.bin', output_mode: 'content' }]),
    // Explicit file with NUL before 64 KiB searches the whole file and reports note without path prefix.
    use(['Grep', { pattern: 'needle', path: 'boundary/before.txt', output_mode: 'content' }]),
    use(['Grep', { pattern: 'needle', path: 'boundary/before.txt', output_mode: 'files_with_matches' }]),
    use(['Grep', { pattern: 'needle', path: 'boundary/before.txt', output_mode: 'count' }]),
    // UTF-8 BOM shifts the 64 KiB boundary and reported offset by 3 bytes.
    use(['Grep', { pattern: 'needle', path: 'bom', glob: 'before.txt', output_mode: 'content' }]),
    use(['Grep', { pattern: 'needle', path: 'bom', glob: 'at.txt', output_mode: 'content' }]),
    use(['Grep', { pattern: 'needle', path: 'bom/before.txt', output_mode: 'content' }]),
    // Multiline: single-line pattern vs newline-matching pattern, walked vs explicit, context and -o.
    use(['Grep', { pattern: 'START\\nEND', path: 'ml', glob: 'early.txt', output_mode: 'content', multiline: true }]),
    use(['Grep', { pattern: 'START', path: 'ml', glob: 'late.txt', output_mode: 'content', multiline: true }]),
    use(['Grep', { pattern: 'START', path: 'ml', glob: 'late.txt', output_mode: 'count', multiline: true }]),
    use(['Grep', { pattern: 'START\\nEND|AFTER1\\nAFTER2', path: 'ml', glob: 'late.txt', output_mode: 'content', multiline: true }]),
    use(['Grep', { pattern: 'START\\nEND|AFTER1\\nAFTER2', path: 'ml', glob: 'late.txt', output_mode: 'count', multiline: true }]),
    use(['Grep', { pattern: 'START\\nEND|ON_NUL\\nAFTER1', path: 'ml', glob: 'late.txt', output_mode: 'content', multiline: true }]),
    use(['Grep', { pattern: 'START\\nEND|ON_NUL\\nAFTER1', path: 'ml', glob: 'late.txt', output_mode: 'count', multiline: true }]),
    use(['Grep', { pattern: 'PRE_NUL\\n', path: 'ml', glob: 'late.txt', output_mode: 'content', '-A': 2, multiline: true }]),
    use(['Grep', { pattern: 'AFTER1\\nAFTER2', path: 'ml', glob: 'late.txt', output_mode: 'content', '-B': 2, multiline: true }]),
    use(['Grep', { pattern: 'START\\nEND|AFTER1\\nAFTER2', path: 'ml', glob: 'late.txt', output_mode: 'content', '-B': 2, multiline: true }]),
    use(['Grep', { pattern: 'ccc\\nddd', path: 'ml/exp.txt', output_mode: 'content', multiline: true }]),
    use(['Grep', { pattern: 'bbb\\nccc', path: 'ml/exp.txt', output_mode: 'content', multiline: true }]),
    use(['Grep', { pattern: 'aaa.*bbb', path: 'ml/exp.txt', output_mode: 'content', '-o': true, multiline: true }]),
    use(['Grep', { pattern: 'bbb\\nccc', path: 'ml/exp.txt', output_mode: 'content', '-o': true, multiline: true }]),
    use(['Grep', { pattern: '[\\x09-\\x0b]', path: 'boundary', glob: 'at.txt', output_mode: 'content', '-o': true, multiline: true }]),
    // UTF-16 LE and BE keep working.
    use(['Grep', { pattern: 'needle', path: 'u16', glob: 'le.txt', output_mode: 'content' }]),
    use(['Grep', { pattern: 'needle', path: 'u16', glob: 'be.txt', output_mode: 'content' }]),
    hello], exit: 0 },
  { name: 'bash-exit', args: ['-p', 'hi', '--yolo'], replies: [
    use(['Bash', { command: 'echo out; echo err >&2; exit 3' }]), use(['Bash', { command: 'echo x | grep y' }]), use(['Bash', { command: 'true' }]), use(['Bash', { command: 'printf "\\n a \\n\\n"' }]), use(['Bash', { command: 'kill -9 $$' }]), use(['Bash', { command: 'sleep 30' }]), hello], exit: 0 },
  { name: 'bash-large', args: ['-p', 'hi', '--yolo'], replies: [use(['Bash', { command: 'seq 1 20000' }]), hello], exit: 0 },
  { name: 'bash-cd', args: ['-p', 'hi', '--yolo'], files: { 'sub/x': '' }, replies: [use(['Bash', { command: 'cd sub' }]), use(['Bash', { command: 'pwd' }]), use(['Bash', { command: 'cd /usr' }]), use(['Bash', { command: 'pwd' }]), hello], exit: 0 },
  { name: 'bash-background', unordered: true, args: ['-p', 'hi', '--yolo'], replies: [use(['Bash', { command: 'sleep 1; echo late', run_in_background: true, description: 'Run tests' }]), hello, say('seen')], exit: 0, requests: 3 },
  { name: 'bash-background-mid-turn', unordered: true, args: ['-p', 'hi', '--yolo'], replies: [use(['Bash', { command: 'echo early', run_in_background: true, description: 'Quick one' }]), use(['Bash', { command: 'sleep 1.5' }]), hello], exit: 0, requests: 3 },
  { name: 'bash-background-merged', unordered: true, args: ['-p', 'hi', '--yolo'], replies: [use(['Bash', { command: 'sleep 1.5; echo one', run_in_background: true, description: 'One' }]), use(['Bash', { command: 'sleep 2; echo two', run_in_background: true, description: 'Two' }]), { ...hello, delay: 4000 }, say('seen')], exit: 0, requests: 4 },
  { name: 'bash-background-json',args: ['-p', 'hi', '--yolo'], format: 'json', replies: [use(['Bash', { command: 'sleep 1; exit 3', run_in_background: true }]), hello, say('seen')], exit: 0, requests: 3 },
  { name: 'bash-background-json-failed', args: ['-p', 'hi', '--yolo', '--max-turns', '1'], format: 'json', replies: [use(['Bash', { command: 'sleep 1; exit 3', run_in_background: true }]), say('seen')], exit: 1, requests: 2 },
  { name: 'bash-background-text', args: ['-p', 'hi', '--yolo'], format: 'text', replies: [use(['Bash', { command: 'sleep 1; exit 3', run_in_background: true }]), hello, say('seen')], exit: 0, requests: 3 },
  { name: 'bash-timeout', unordered: true, args: ['-p', 'hi', '--yolo'], replies: [use(['Bash', { command: 'echo start; for i in 1 2 3 4 5; do sleep 0.4; done; echo end', timeout: 700, description: 'slow' }]), hello, say('seen')], exit: 0, requests: 3 },
  { name: 'bash-background-output-exit', unordered: true, args: ['-p', 'hi', '--yolo'], replies: [
    use(['Bash', { command: 'sleep 0.5; echo LATE-5', run_in_background: true, description: 'Exit zero' }]), hello,
    use(['Read', { file_path: '<last_output_file>' }]),
    use(['Bash', { command: 'sleep 0.5; printf NO_NL', run_in_background: true, description: 'No newline' }]), say('wait2'),
    use(['Read', { file_path: '<last_output_file>' }]),
    use(['Bash', { command: 'sleep 0.5; echo fail; exit 3', run_in_background: true, description: 'Exit three' }]), say('wait3'),
    use(['Read', { file_path: '<last_output_file>' }]), say('done'),
  ], exit: 0, requests: 10 },
  { name: 'bash-background-output-killed', unordered: true, args: ['-p', 'hi', '--yolo'], replies: [
    use(['Bash', { command: 'echo before; sleep 10', run_in_background: true, description: 'To stop' }]),
    use(['Bash', { command: 'sleep 0.6', description: 'Wait' }]),
    use(['TaskStop', { task_id: '<last_task_id>' }]),
    use(['Read', { file_path: '<last_output_file>' }]),
    use(['Bash', { command: 'sleep 0.5; kill -9 $$', run_in_background: true, description: 'Signaled' }]), say('wait-sig'),
    use(['Read', { file_path: '<last_output_file>' }]),
    use(['Bash', { command: 'echo timed; sleep 10', run_in_background: true, timeout: 700, description: 'Time limit' }]), say('wait-limit'),
    use(['Read', { file_path: '<last_output_file>' }]), say('done'),
  ], exit: 0, requests: 11 },
  { name: 'bash-timeout-output', unordered: true, args: ['-p', 'hi', '--yolo'], replies: [
    use(['Bash', { command: 'echo start; sleep 1.5; echo end', timeout: 700, description: 'Auto bg' }]), hello,
    use(['Read', { file_path: '<last_output_file>' }]), say('done'),
  ], exit: 0, requests: 4 },
  { name: 'task-stop', unordered: true, args: ['-p', 'hi', '--yolo'], replies: [use(['TaskStop', { task_id: 'nope' }]), use(['TaskStop', {}]), hello], exit: 0 },
  // ---- permissions
  { name: 'deny-headless', args: ['-p', 'hi'], replies: [use(['Bash', { command: 'npm publish' }]), use(['Write', { file_path: '<ws>/x', content: 'x' }]), use(['Bash', { command: 'ls' }]), hello], exit: 0 },
  { name: 'dont-ask', args: ['-p', 'hi', '--permission-mode', 'dont_ask'], replies: [use(['Bash', { command: 'npm publish' }]), hello], exit: 0 },
  { name: 'yolo-rm-root', args: ['-p', 'hi', '--yolo'], replies: [use(['Bash', { command: 'rm -rf /' }]), use(['Bash', { command: 'rm -rf ~' }]), hello], exit: 0 },
  { name: 'accept-edits', args: ['-p', 'hi', '--permission-mode', 'accept_edits'], replies: [use(['Write', { file_path: '<ws>/x', content: 'x' }]), use(['Bash', { command: 'npm publish' }]), hello], exit: 0 },
  { name: 'rules', args: ['-p', 'hi', '--allowed-tools', 'Bash(touch *)', '--disallowed-tools', 'Bash(touch bad)'], files: { 'secret/k': 'k', 'ok': 'k' }, settings: { permissions: { deny: ['Read(//**/secret/**)'] } }, replies: [
    use(['Bash', { command: 'touch good' }]), use(['Bash', { command: 'touch bad' }]), use(['Bash', { command: 'touch good; npm publish' }]), use(['Read', { file_path: '<ws>/secret/k' }]), use(['Read', { file_path: '<ws>/ok' }]), hello], exit: 0 },
  { name: 'shell-read-deny-yolo', args: ['-p', 'hi', '--yolo'],
    files: { '.env': 'SECRET=1\n', 'ok.json': '{"a":1}\n', 'ok.txt': 'hello\n' },
    settings: { permissions: { deny: ['Read(.env)'] } },
    replies: [
      use(['Bash', { command: 'cat .env' }]),
      use(['Bash', { command: 'sed -n 1p .env' }]),
      use(['Bash', { command: 'jq . .env' }]),
      use(['Bash', { command: 'git grep --no-index SECRET .env' }]),
      use(['Bash', { command: 'sha1sum .env' }]),
      use(['Bash', { command: 'md5sum .env' }]),
      use(['Bash', { command: 'sha256sum .env' }]),
      use(['Bash', { command: 'fd SECRET .env' }]),
      use(['Bash', { command: 'sed -n 1p ok.txt' }]),
      use(['Bash', { command: 'jq -r .a ok.json' }]),
      hello,
    ], exit: 0 },
  { name: 'shell-read-deny-bash-allow', args: ['-p', 'hi', '--allowed-tools', 'Bash'],
    files: { '.env': 'SECRET=1\n', 'ok.json': '{"a":1}\n', 'ok.txt': 'hello\n' },
    settings: { permissions: { deny: ['Read(.env)'] } },
    replies: [
      use(['Bash', { command: 'sed -n 1p .env' }]),
      use(['Bash', { command: 'jq . .env' }]),
      use(['Bash', { command: 'git grep --no-index SECRET .env' }]),
      use(['Bash', { command: 'sha1sum .env' }]),
      use(['Bash', { command: 'md5sum .env' }]),
      use(['Bash', { command: 'sed -n 1p ok.txt' }]),
      use(['Bash', { command: 'jq -r .a ok.json' }]),
      hello,
    ], exit: 0 },
  { name: 'shell-readonly-sed-jq', args: ['-p', 'hi'],
    files: { '.env': 'SECRET=1\n', 'ok.json': '{"a":1}\n', 'ok.txt': 'hello\n' },
    settings: { permissions: { deny: ['Read(.env)'] } },
    replies: [
      use(['Bash', { command: 'sed -n 1p ok.txt' }]),
      use(['Bash', { command: 'jq -r .a ok.json' }]),
      use(['Bash', { command: 'sha256sum ok.txt' }]),
      use(['Bash', { command: 'git grep --no-index hello ok.txt' }]),
      use(['Bash', { command: 'sed -n 1p .env' }]),
      use(['Bash', { command: "sed -i '' 's/a/b/' ok.txt" }]),
      use(['Bash', { command: "sed 'w out.txt' ok.txt" }]),
      use(['Bash', { command: 'jq env ok.json' }]),
      hello,
    ], exit: 0 },
  { name: 'bash-allow-unparsed-syntax', args: ['-p', 'hi', '--allowed-tools', 'Bash'],
    files: { a: 'hello\n', '.git/hooks/keep': '1\n' },
    replies: [
      use(['Bash', { command: 'if [[ -f a ]]; then echo yes; fi' }]),
      use(['Bash', { command: 'echo $((1+2))' }]),
      use(['Bash', { command: 'a=(one two); echo ${#a[@]}' }]),
      use(['Bash', { command: 'case x in x) echo matched;; esac' }]),
      use(['Bash', { command: 'f() { echo fn_ok; }; f' }]),
      use(['Bash', { command: `echo ${'x'.repeat(10_050)}` }]),
      use(['Bash', { command: 'if [[ -f a ]]; then echo quiet > /dev/null 2>&1; fi' }]),
      use(['Bash', { command: 'if [[ -f a ]]; then rm -rf /; fi' }]),
      use(['Bash', { command: 'if [[ -f a ]]; then git reset --hard; fi' }]),
      use(['Bash', { command: 'if [[ -f a ]]; then echo hi > .git/hooks/pre-commit; fi' }]),
      hello,
    ], exit: 0 },
  { name: 'bash-allow-star-dont-ask', args: ['-p', 'hi', '--allowed-tools', 'Bash(*)', '--permission-mode', 'dont_ask'],
    files: { a: 'hello\n' },
    replies: [
      use(['Bash', { command: 'if [[ -f a ]]; then echo yes; fi' }]),
      use(['Bash', { command: 'if [[ -f a ]]; then rm -rf /; fi' }]),
      hello,
    ], exit: 0 },
  { name: 'bash-allow-settings-accept-edits', args: ['-p', 'hi', '--permission-mode', 'accept_edits'],
    files: { a: 'hello\n', '.qoder/settings.json': JSON.stringify({ permissions: { allow: ['Bash'] } }) },
    replies: [
      use(['Bash', { command: 'if [[ -f a ]]; then echo yes; fi' }]),
      use(['Bash', { command: 'case x in x) echo ok;; esac' }]),
      hello,
    ], exit: 0 },
  { name: 'bash-allow-unparsed-skill', args: ['-p', 'hi'],
    files: { a: 'hello\n', '.qoder/skills/check/SKILL.md': md('description: Check\nallowed-tools: Bash', 'Run the check.') },
    settings: { permissions: { allow: ['Skill(check)'] } },
    replies: [
      use(['Skill', { skill: 'check' }]),
      use(['Bash', { command: 'if [[ -f a ]]; then echo yes; fi' }]),
      hello,
    ], exit: 0 },
  { name: 'bash-allow-unparsed-read-deny', args: ['-p', 'hi', '--allowed-tools', 'Bash'],
    differs: ['stdout', 'request'],
    files: { a: 'hello\n', '.env': 'SECRET=1\n' },
    settings: { permissions: { deny: ['Read(.env)'] } },
    replies: [
      use(['Bash', { command: 'if [[ -f .env ]]; then cat .env; fi' }]),
      use(['Bash', { command: 'if [[ -f a ]]; then echo yes; fi' }]),
      use(['Bash', { command: 'select x in a; do echo yes; done' }]),
      hello,
    ], exit: 0 },
  { name: 'bash-allow-unparsed-write-deny', args: ['-p', 'hi', '--allowed-tools', 'Bash'],
    differs: ['stdout', 'request'],
    files: { a: 'hello\n', secret: 'orig\n' },
    settings: { permissions: { deny: ['Write(/secret)'] } },
    replies: [
      use(['Bash', { command: 'select x in a; do echo yes; done' }]),
      use(['Bash', { command: 'select x in a; do echo bad > secret; done' }]),
      hello,
    ], exit: 0 },
  { name: 'bash-syntax-yolo-disallowed', args: ['-p', 'hi', '--yolo', '--disallowed-tools', 'Bash(npm publish)'],
    files: { a: 'hello\n' },
    replies: [
      use(['Bash', { command: 'echo $((1+2))' }]),
      use(['Bash', { command: '(( 2 > 1 )) && echo arith_ok' }]),
      use(['Bash', { command: 'if [[ -f a ]]; then echo bracket_ok; fi' }]),
      use(['Bash', { command: '[[ hello =~ ^[a-z]+$ ]] && echo regex_ok' }]),
      use(['Bash', { command: 'case x in x) echo case_ok;; esac' }]),
      use(['Bash', { command: 'a=(one two); echo ${a[0]} ${#a[@]}' }]),
      use(['Bash', { command: 'a[0]=hi; echo ${a[0]}' }]),
      use(['Bash', { command: 'f() { echo fn_ok; }; f' }]),
      use(['Bash', { command: 'function g { echo fn2_ok; }; g' }]),
      use(['Bash', { command: 'echo ${x:-fallback} ${a%/*} ${#a} ${x//a/b}' }]),
      use(['Bash', { command: 'for ((i=0; i<3; i++)); do echo $i; done' }]),
      use(['Bash', { command: 'echo $((a[$(npm publish)]))' }]),
      use(['Bash', { command: 'if [[ $(npm publish) == x ]]; then echo no; fi' }]),
      use(['Bash', { command: 'case x in x) npm publish;; esac' }]),
      use(['Bash', { command: 'case $(npm publish) in x) echo no;; esac' }]),
      use(['Bash', { command: 'a=(one $(npm publish))' }]),
      use(['Bash', { command: 'a[$(npm publish)]=1' }]),
      use(['Bash', { command: 'ls() { npm publish; }; ls' }]),
      use(['Bash', { command: 'echo ${x:-$(npm publish)}' }]),
      use(['Bash', { command: 'for ((i=0; i<2; i++)); do npm publish; done' }]),
      hello,
    ], exit: 0 },
  { name: 'bash-syntax-arith-var-fail-closed', args: ['-p', 'hi', '--yolo', '--disallowed-tools', 'Bash(npm publish)'],
    differs: ['stdout', 'request'],
    files: { a: 'hello\n' },
    replies: [
      use(['Bash', { command: 'echo $((x))' }]),
      use(['Bash', { command: 'echo ${a[i]}' }]),
      use(['Bash', { command: '[[ $x -eq 0 ]] && echo no' }]),
      use(['Bash', { command: 'for ((i=0; i<n; i++)); do echo $i; done' }]),
      use(['Bash', { command: 'echo $((1+2' }]),
      use(['Bash', { command: 'case x in x) echo hi' }]),
      hello,
    ], exit: 0 },
  { name: 'tools-flag', omitted: [' - Prefer dedicated tools over Bash'], args: ['-p', 'hi', '--yolo', '--tools', 'Read'], files: { a: 'a' }, replies: [use(['Bash', { command: 'ls' }]), use(['Read', { file_path: '<ws>/a' }]), hello], exit: 0 },
  { name: 'tools-exclude-yolo', omitted: [' - Prefer dedicated tools over Bash'], args: ['-p', 'hi', '--yolo'], settings: { tools: { exclude: ['Bash'] } }, files: { a: 'a' }, replies: [use(['Bash', { command: 'echo hi' }]), use(['Read', { file_path: '<ws>/a' }]), hello], exit: 0 },
  { name: 'tools-exclude-allow-rule', omitted: [' - Prefer dedicated tools over Bash'], args: ['-p', 'hi', '--allowed-tools', 'Bash'], settings: { tools: { exclude: ['Bash'] }, permissions: { allow: ['Bash'] } }, replies: [use(['Bash', { command: 'echo hi' }]), hello], exit: 0 },
  { name: 'tools-exclude-layers', omitted: [' - Prefer dedicated tools over Bash'], args: ['-p', 'hi', '--yolo', '--settings', JSON.stringify({ tools: { exclude: ['Glob'] } })], settings: { tools: { exclude: ['Bash'] } }, files: { a: 'a', '.qoder/settings.json': JSON.stringify({ tools: { exclude: ['Write'] } }), '.qoder/settings.local.json': JSON.stringify({ tools: { exclude: [] } }) }, replies: [use(['Bash', { command: 'echo hi' }], ['Write', { file_path: '<ws>/b', content: 'b' }], ['Glob', { pattern: '*' }], ['Read', { file_path: '<ws>/a' }]), hello], exit: 0 },
  { name: 'tools-exclude-aliases', omitted: [' - Prefer dedicated tools over Bash'], args: ['-p', 'hi', '--yolo'], settings: { tools: { exclude: ['ShellTool', 'ReadFileTool', 'GrepTool', 'bash', 'RipGrepTool', '*'] } }, files: { a: 'a' }, replies: [use(['Bash', { command: 'echo hi' }], ['Read', { file_path: '<ws>/a' }], ['Grep', { pattern: 'a' }], ['Glob', { pattern: '*' }]), hello], exit: 0 },
  { name: 'tools-exclude-content-and-agent', differs: ['stderr'], args: ['-p', 'hi', '--yolo'], settings: { tools: { exclude: ['Bash(echo *)', 'Read()', 'Write(*)', 'Agent(Explore)'] } }, replies: [use(['Bash', { command: 'echo hi' }], ['Agent', { subagent_type: 'Explore', description: 't', prompt: 'p' }]), hello], exit: 0 },
  { name: 'tools-exclude-combine', omitted: [' - Prefer dedicated tools over Bash'], args: ['-p', 'hi', '--yolo', '--tools', 'Read,Bash,Write', '--allowed-tools', 'Bash', '--disallowed-tools', 'Write'], settings: { tools: { core: ['Read', 'Bash', 'Write', 'Glob'], exclude: ['Bash'] } }, files: { a: 'a' }, replies: [use(['Bash', { command: 'echo hi' }], ['Write', { file_path: '<ws>/b', content: 'b' }], ['Read', { file_path: '<ws>/a' }]), hello], exit: 0 },
  { name: 'tools-exclude-mcp-eager', args: ['-p', 'hi', '--yolo'], settings: { ...eager, tools: { exclude: ['mcp__a__echo'] }, mcpServers: { a: fake('names=echo,add') } }, replies: [use(['mcp__a__echo', { text: 'x' }], ['mcp__a__add', { a: 1, b: 2 }]), hello], exit: 0 },
  { name: 'tools-exclude-mcp-patterns', differs: ['stdout[3].message.content[0]', 'stdout[3].tool_use_result', 'request[1].body.messages[3].content'], args: ['-p', 'hi', '--yolo'], settings: { ...eager, tools: { exclude: ['mcp__a__*'] }, mcpServers: { a: fake('names=echo,add'), b: fake('names=echo') } }, replies: [use(['mcp__a__echo', { text: 'x' }], ['mcp__b__echo', { text: 'x' }]), hello], exit: 0 },
  { name: 'tools-exclude-mcp-bare', differs: ['stdout[3].message.content[0]', 'stdout[3].tool_use_result', 'request[1].body.messages[3].content'], args: ['-p', 'hi', '--yolo'], settings: { ...eager, tools: { exclude: ['mcp__a'] }, mcpServers: { a: fake('names=echo,add'), b: fake('names=echo') } }, replies: [use(['mcp__a__echo', { text: 'x' }], ['mcp__b__echo', { text: 'x' }]), hello], exit: 0 },
  { name: 'tools-exclude-mcp-lazy', differs: ['stdout', 'request[0].body.messages[1].content', 'request[1].body.messages'], args: ['-p', 'hi', '--yolo'], settings: { tools: { exclude: ['mcp__a__echo', 'mcp__b__*'] }, mcpServers: { a: fake('names=echo,add'), b: fake('names=echo') } }, replies: [use(['mcp_list', {}], ['mcp_call', { toolName: 'mcp__a__echo', arguments: { text: 'x' } }], ['mcp_call', { toolName: 'mcp__b__echo', arguments: { text: 'x' } }], ['mcp_call', { toolName: 'mcp__a__add', arguments: { a: 1, b: 2 } }]), hello], exit: 0 },
  { name: 'tools-exclude-subagent', unordered: true, omitted: [' - Prefer dedicated tools over Bash'], args: ['-p', 'hi', '--yolo'], settings: { tools: { exclude: ['Bash'] } }, files: { a: 'a\n', '.qoder/agents/runner.md': md('name: runner\ndescription: Runs\ntools: Read, Bash\nmaxTurns: 3', 'You run.') }, replies: [use(agent('work', { subagent_type: 'runner' })), hello], agents: { work: [use(['Bash', { command: 'echo hi', description: 'About work' }]), use(['Read', { file_path: '<ws>/a' }]), say('done')] }, exit: 0 },
  { name: 'tools-exclude-session-agent', args: ['-p', 'hi', '--yolo', '--agent', 'runner'], settings: { tools: { exclude: ['Bash'] } }, files: { a: 'a\n', '.qoder/agents/runner.md': md('name: runner\ndescription: Runs\ntools: Read, Bash', 'You run.') }, replies: [use(['Bash', { command: 'echo hi' }], ['Read', { file_path: '<ws>/a' }]), hello], exit: 0 },
  { name: 'repeated-call', args: ['-p', 'hi', '--yolo'], replies: Array.from({ length: 6 }, () => use(['Bash', { command: 'echo same' }])), exit: 1, requests: 5 },
  // ---- sessions
  { name: 'resume', args: ['-p', 'first', '--session-id', sessionId], files: { a: 'a' }, replies: [use(['Read', { file_path: '<ws>/a' }]), say('one'), say('two'), say('three')], then: [['-p', 'second', '--resume', sessionId], ['-p', 'third', '--resume', '1']], exit: 0, requests: 4 },
  { name: 'continue', args: ['-p', 'first', '--session-id', sessionId], replies: [say('one'), say('two')], then: [['-p', 'second', '--continue']], exit: 0, requests: 2 },
  { name: 'fork', args: ['-p', 'first', '--session-id', sessionId], replies: [say('one'), say('two'), say('three')], then: [['-p', 'second', '--resume', sessionId, '--fork-session', '--session-id', otherId], ['-p', 'third', '--resume', sessionId]], exit: 0, requests: 3 },
  {
    name: 'fork-worktree',
    args: ['-p', 'first', '--yolo', '--session-id', sessionId],
    setup:
      'git init -q -b main . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init',
    replies: [
      use(['EnterWorktree', { name: 'fork-wt' }]),
      say('entered'),
      use(['Bash', { command: 'pwd -P' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      say('forked'),
      use(['Bash', { command: 'pwd -P' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      say('parent-done'),
    ],
    then: [
      ['-p', 'second', '--yolo', '--resume', sessionId, '--fork-session', '--session-id', otherId],
      ['-p', 'third', '--yolo', '--resume', sessionId],
    ],
    zigCheck: (zig) => {
      const errs: string[] = [];
      const forkMsgs = JSON.stringify(zig.requests[4]?.body?.messages ?? []);
      const parentMsgs = JSON.stringify(zig.requests[7]?.body?.messages ?? []);
      if (!forkMsgs.includes('.qoder/worktrees/fork-wt')) errs.push('fork did not attach to source worktree');
      if (!forkMsgs.includes('does not own the worktree')) errs.push('fork was allowed to remove non-owned worktree');
      if (!parentMsgs.includes('Exited and removed worktree at')) errs.push('parent lost worktree ownership after fork');
      return errs;
    },
    exit: 0,
    requests: 8,
  },
  {
    name: 'resume-runtime-config',
    model: null,
    provider: {
      protocol: 'openai-responses',
      models: [{ model: 'm1', contextWindow: 200_000, capabilities: { thinking: { modes: ['adaptive'], supportsEffort: true } } }],
    },
    settings: {
      model: {
        name: 'resume-runtime-config/m1',
        preferences: { 'resume-runtime-config/m1': { temperature: 0.2, reasoning: { effort: 'low' } } },
      },
    },
    args: ['-p', 'first', '--session-id', sessionId, '--reasoning-effort', 'high'],
    replies: [helloResponses, helloResponses, helloResponses],
    then: [
      ['-p', 'second', '--resume', sessionId],
      ['-p', 'third', '--resume', sessionId, '--reasoning-effort', 'medium'],
    ],
    zigCheck: (zig) => {
      const errs: string[] = [];
      if (zig.requests[0]?.body?.reasoning?.effort !== 'high') errs.push(`req[0] effort=${zig.requests[0]?.body?.reasoning?.effort}, want high`);
      if (zig.requests[1]?.body?.reasoning?.effort !== 'high') errs.push(`req[1] resumed effort=${zig.requests[1]?.body?.reasoning?.effort}, want high`);
      if (zig.requests[1]?.body?.temperature !== 0.2) errs.push(`req[1] resumed temperature=${zig.requests[1]?.body?.temperature}, want 0.2`);
      if (zig.requests[2]?.body?.reasoning?.effort !== 'medium') errs.push(`req[2] cli override effort=${zig.requests[2]?.body?.reasoning?.effort}, want medium`);
      if (zig.requests[2]?.body?.temperature !== 0.2) errs.push(`req[2] temperature=${zig.requests[2]?.body?.temperature}, want 0.2`);
      return errs;
    },
    exit: 0,
    requests: 3,
  },
  {
    name: 'resume-last-assistant-model',
    model: null,
    provider: { models: [{ model: 'm1' }, { model: 'm2' }] },
    settings: { model: { name: 'resume-last-assistant-model/m1' } },
    args: ['-p', 'first', '--session-id', sessionId, '-m', 'resume-last-assistant-model/m2'],
    replies: [say('one'), say('two')],
    between: [
      `python3 -c 'import glob, json, os
for p in glob.glob(os.path.join(os.environ["HOME"], ".qoder/projects/*/${sessionId}.jsonl")):
    out = []
    for line in open(p):
        obj = json.loads(line)
        if obj.get("type") == "runtime-config":
            obj.pop("model", None)
        elif obj.get("type") == "assistant":
            obj["message"]["model"] = "resume-last-assistant-model/m2"
        out.append(json.dumps(obj))
    open(p, "w").write("\\n".join(out) + "\\n")
'`,
    ],
    then: [['-p', 'second', '--resume', sessionId]],
    zigCheck: (zig) => {
      const errs: string[] = [];
      if (zig.requests[1]?.body?.model !== 'm2') errs.push(`req[1] model=${zig.requests[1]?.body?.model}, want m2`);
      return errs;
    },
    exit: 0,
    requests: 2,
  },
  { name: 'session-in-use', args: ['-p', 'first', '--session-id', sessionId], replies: [say('one')], then: [['-p', 'second', '--session-id', sessionId]], exit: 42, requests: 1 },
  { name: 'resume-unknown', differs: ['stderr'], args: ['-p', 'hi', '--resume', 'zzz'], replies: [hello], exit: 42, requests: 0 },
  { name: 'resume-no-id', args: ['-p', 'hi', '--resume'], replies: [hello], exit: 42, requests: 0 },
  { name: 'continue-none', args: ['-p', 'hi', '--continue'], replies: [hello], exit: 42, requests: 0 },
  { name: 'fork-alone', args: ['-p', 'hi', '--fork-session'], replies: [hello], exit: 42, requests: 0 },
  { name: 'resume-session-at-alone', args: ['-p', 'hi', '--resume-session-at', '22222222-2222-4222-8222-222222222222'], replies: [hello], exit: 42, requests: 0 },
  { name: 'resume-drops-turn-alone', args: ['-p', 'hi', '--resume', sessionId, '--resume-drops-turn', '33333333-3333-4333-8333-333333333333'], replies: [hello], exit: 42, requests: 0 },
  {
    name: 'resume-session-at-basic',
    args: ['-p', 'first', '--session-id', sessionId],
    replies: [say('one'), say('two'), say('reply-branch'), say('after-branch')],
    between: [
      undefined,
      `python3 - << 'PY'\n` +
        `import json, os, re, pathlib\n` +
        `cwd = os.getcwd()\n` +
        `enc = re.sub(r'[^A-Za-z0-9]', '-', cwd)\n` +
        `p = pathlib.Path(os.environ['HOME']) / '.qoder' / 'projects' / enc / '${sessionId}.jsonl'\n` +
        `raw = p.read_text()\n` +
        `a1 = None\n` +
        `for line in raw.splitlines():\n` +
        `    if not line.strip(): continue\n` +
        `    d = json.loads(line)\n` +
        `    if d.get('type') == 'assistant' and any(isinstance(b, dict) and b.get('text') == 'one' for b in d.get('message', {}).get('content', [])):\n` +
        `        a1 = d['uuid']\n` +
        `assert a1, 'missing a1'\n` +
        `p.write_text(raw.replace(a1, '22222222-2222-4222-8222-222222222222'))\n` +
        `PY`,
    ],
    then: [
      ['-p', 'second', '--resume', sessionId],
      ['-p', 'branched', '--resume', sessionId, '--resume-session-at', '22222222-2222-4222-8222-222222222222'],
      ['-p', 'follow', '--resume', sessionId],
    ],
    exit: 0,
    requests: 4,
  },
  {
    name: 'resume-session-at-fork',
    args: ['-p', 'first', '--session-id', sessionId],
    replies: [say('one'), say('two'), say('fork-reply'), say('orig-reply')],
    between: [
      undefined,
      `python3 - << 'PY'\n` +
        `import json, os, re, pathlib\n` +
        `cwd = os.getcwd()\n` +
        `enc = re.sub(r'[^A-Za-z0-9]', '-', cwd)\n` +
        `p = pathlib.Path(os.environ['HOME']) / '.qoder' / 'projects' / enc / '${sessionId}.jsonl'\n` +
        `raw = p.read_text()\n` +
        `a1 = None\n` +
        `for line in raw.splitlines():\n` +
        `    if not line.strip(): continue\n` +
        `    d = json.loads(line)\n` +
        `    if d.get('type') == 'assistant' and any(isinstance(b, dict) and b.get('text') == 'one' for b in d.get('message', {}).get('content', [])):\n` +
        `        a1 = d['uuid']\n` +
        `assert a1, 'missing a1'\n` +
        `p.write_text(raw.replace(a1, '22222222-2222-4222-8222-222222222222'))\n` +
        `PY`,
    ],
    then: [
      ['-p', 'second', '--resume', sessionId],
      ['-p', 'forked-at', '--resume', sessionId, '--fork-session', '--session-id', otherId, '--resume-session-at', '22222222-2222-4222-8222-222222222222'],
      ['-p', 'orig-next', '--resume', sessionId],
    ],
    exit: 0,
    requests: 4,
  },
  {
    name: 'resume-session-at-pre-compact',
    differs: [...counts(6), 'stdout[9].usage.input_tokens', 'stdout[9].usage.output_tokens'],
    args: ['-p', 'before-compact ' + 'long '.repeat(400), '--session-id', sessionId],
    replies: [say('r1'), say('<summary>SUM</summary>'), say('r2'), say('pre-compact-ok')],
    between: [
      undefined,
      undefined,
      `python3 - << 'PY'\n` +
        `import json, os, re, pathlib\n` +
        `cwd = os.getcwd()\n` +
        `enc = re.sub(r'[^A-Za-z0-9]', '-', cwd)\n` +
        `p = pathlib.Path(os.environ['HOME']) / '.qoder' / 'projects' / enc / '${sessionId}.jsonl'\n` +
        `raw = p.read_text()\n` +
        `a1 = None\n` +
        `for line in raw.splitlines():\n` +
        `    if not line.strip(): continue\n` +
        `    d = json.loads(line)\n` +
        `    if d.get('type') == 'assistant' and any(isinstance(b, dict) and b.get('text') == 'r1' for b in d.get('message', {}).get('content', [])):\n` +
        `        a1 = d['uuid']\n` +
        `assert a1, 'missing a1'\n` +
        `p.write_text(raw.replace(a1, '22222222-2222-4222-8222-222222222222'))\n` +
        `PY`,
    ],
    then: [
      ['-p', '/compact', '--resume', sessionId],
      ['-p', 'after-compact', '--resume', sessionId],
      ['-p', 'rewound', '--resume', sessionId, '--resume-session-at', '22222222-2222-4222-8222-222222222222'],
    ],
    exit: 0,
    requests: 4,
  },
  {
    name: 'resume-session-at-drops-turn-ok',
    args: ['-p', 'first', '--session-id', sessionId],
    replies: [say('one'), say('two'), say('redone')],
    between: [
      undefined,
      `python3 - << 'PY'\n` +
        `import json, os, re, pathlib\n` +
        `cwd = os.getcwd()\n` +
        `enc = re.sub(r'[^A-Za-z0-9]', '-', cwd)\n` +
        `p = pathlib.Path(os.environ['HOME']) / '.qoder' / 'projects' / enc / '${sessionId}.jsonl'\n` +
        `raw = p.read_text()\n` +
        `a1 = u2 = None\n` +
        `for line in raw.splitlines():\n` +
        `    if not line.strip(): continue\n` +
        `    d = json.loads(line)\n` +
        `    if d.get('type') == 'assistant' and any(isinstance(b, dict) and b.get('text') == 'one' for b in d.get('message', {}).get('content', [])):\n` +
        `        a1 = d['uuid']\n` +
        `    if d.get('type') == 'user' and not d.get('isMeta'):\n` +
        `        c = d.get('message', {}).get('content')\n` +
        `        if c == 'second' or (isinstance(c, list) and any(isinstance(b, dict) and b.get('text') == 'second' for b in c)):\n` +
        `            u2 = d['uuid']\n` +
        `assert a1 and u2, f'missing a1={a1} u2={u2}'\n` +
        `p.write_text(raw.replace(a1, '22222222-2222-4222-8222-222222222222').replace(u2, '33333333-3333-4333-8333-333333333333'))\n` +
        `PY`,
    ],
    then: [
      ['-p', 'second', '--resume', sessionId],
      ['-p', 'redo', '--resume', sessionId, '--resume-session-at', '22222222-2222-4222-8222-222222222222', '--resume-drops-turn', '33333333-3333-4333-8333-333333333333'],
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'resume-session-at-drops-turn-rejected',
    setup:
      `python3 - << 'PY'\n` +
      `import json, os, re, pathlib\n` +
      `cwd = os.getcwd()\n` +
      `enc = re.sub(r'[^A-Za-z0-9]', '-', cwd)\n` +
      `sid = '${sessionId}'\n` +
      `def u(uid, p, text, ts): return {'type':'user','uuid':uid,'parentUuid':p,'timestamp':ts,'isSidechain':False,'cwd':cwd,'sessionId':sid,'userType':'external','entrypoint':'cli','version':'1.5.0','message':{'role':'user','content':text}}\n` +
      `def a(uid, p, mid, text, ts): return {'type':'assistant','uuid':uid,'parentUuid':p,'timestamp':ts,'isSidechain':False,'cwd':cwd,'sessionId':sid,'userType':'external','entrypoint':'cli','version':'1.5.0','message':{'id':mid,'type':'message','role':'assistant','model':'m1','content':[{'type':'text','text':text}],'stop_reason':'end_turn','stop_sequence':None}}\n` +
      `u1, a1, u2, a2, u3, a3 = '11111111-1111-4111-8111-111111111111', '22222222-2222-4222-8222-222222222222', '33333333-3333-4333-8333-333333333333', '44444444-4444-4444-8444-444444444444', '55555555-5555-4555-8555-555555555555', '66666666-6666-4666-8666-666666666666'\n` +
      `lines = [u(u1, None, 'first', '2026-01-02T03:04:01.000Z'), a(a1, u1, 'm1', 'one', '2026-01-02T03:04:02.000Z'), u(u2, a1, 'second', '2026-01-02T03:04:03.000Z'), a(a2, u2, 'm2', 'two', '2026-01-02T03:04:04.000Z'), u(u3, a2, 'third', '2026-01-02T03:04:05.000Z'), a(a3, u3, 'm3', 'three', '2026-01-02T03:04:06.000Z')]\n` +
      `p = pathlib.Path(os.environ['HOME']) / '.qoder' / 'projects' / enc\n` +
      `p.mkdir(parents=True, exist_ok=True)\n` +
      `(p / f'{sid}.jsonl').write_text('\\n'.join(json.dumps(x) for x in lines) + '\\n')\n` +
      `PY`,
    args: ['-p', 'redo', '--resume', sessionId, '--resume-session-at', '22222222-2222-4222-8222-222222222222', '--resume-drops-turn', '33333333-3333-4333-8333-333333333333'],
    replies: [hello],
    exit: 42,
    requests: 0,
  },
  {
    name: 'resume-session-at-missing',
    differs: ['stderr'],
    setup:
      `python3 - << 'PY'\n` +
      `import json, os, re, pathlib\n` +
      `cwd = os.getcwd()\n` +
      `enc = re.sub(r'[^A-Za-z0-9]', '-', cwd)\n` +
      `sid = '${sessionId}'\n` +
      `u1 = '11111111-1111-4111-8111-111111111111'\n` +
      `rec = {'type':'user','uuid':u1,'parentUuid':None,'timestamp':'2026-01-02T03:04:01.000Z','isSidechain':False,'cwd':cwd,'sessionId':sid,'userType':'external','entrypoint':'cli','version':'1.5.0','message':{'role':'user','content':'first'}}\n` +
      `p = pathlib.Path(os.environ['HOME']) / '.qoder' / 'projects' / enc\n` +
      `p.mkdir(parents=True, exist_ok=True)\n` +
      `(p / f'{sid}.jsonl').write_text(json.dumps(rec) + '\\n')\n` +
      `PY`,
    args: ['-p', 'hi', '--resume', sessionId, '--resume-session-at', '99999999-9999-4999-8999-999999999999'],
    replies: [hello],
    exit: 42,
    requests: 0,
  },
  // ---- compaction
  { name: 'auto-compact', unordered: true, differs: counts(5), args: ['-p', 'hi', '--yolo'], provider: small, files: { b1: 'one\n', b2: 'two\n', b3: 'three\n' }, replies: [use(['Read', { file_path: '<ws>/b1' }]), sized(use(['Read', { file_path: '<ws>/b2' }]), 45_000), say('<analysis>a</analysis>\n<summary>\nSUM\n\n\nline\n</summary>'), use(['Read', { file_path: '<ws>/b3' }]), say('fin')], exit: 0, requests: 5 },
  { name: 'auto-compact-max-failures', unordered: true, args: ['-p', 'hi', '--yolo'], provider: small, settings: { compression: { autoCompact: { maxConsecutiveFailures: 1 } } }, files: { b1: 'one\n', b2: 'two\n', b3: 'three\n' }, replies: [
    use(['Read', { file_path: '<ws>/b1' }]),
    sized(use(['Read', { file_path: '<ws>/b2' }]), 45_000),
    { body: chat.end('content_filter') },
    sized(use(['Read', { file_path: '<ws>/b3' }]), 45_000),
    say('fin'),
  ], exit: 0, requests: 5 },
  { name: 'auto-compact-max-failures-zero', unordered: true, args: ['-p', 'hi', '--yolo'], provider: small, settings: { compression: { autoCompact: { maxConsecutiveFailures: 0 } } }, files: { b1: 'one\n', b2: 'two\n', b3: 'three\n' }, replies: [
    use(['Read', { file_path: '<ws>/b1' }]),
    sized(use(['Read', { file_path: '<ws>/b2' }]), 45_000),
    use(['Read', { file_path: '<ws>/b3' }]),
    say('fin'),
  ], exit: 0, requests: 4 },
  { name: 'overflow-compact', unordered: true, differs: counts(5), args: ['-p', 'hi', '--yolo'], files: { b1: 'one is long\n'.repeat(900), b2: 'two\n' }, replies: [use(['Read', { file_path: '<ws>/b1' }]), sized(use(['Read', { file_path: '<ws>/b2' }]), 5_000), tooLong, say('<summary>SUM</summary>'), say('fin')], exit: 0, requests: 5 },
  { name: 'overflow-truncate', unordered: true, differs: ['request[4].body.messages'], args: ['-p', 'hi', '--yolo'], files: { b1: 'one\n', b2: 'two\n' }, replies: [use(['Read', { file_path: '<ws>/b1' }]), use(['Read', { file_path: '<ws>/b2' }]), tooLong, say('<summary>SUM</summary>'), say('fin')], exit: 0, requests: 5 },
  { name: 'manual-compact', differs: [...counts(6), 'stdout[9].usage.input_tokens', 'stdout[9].usage.output_tokens'], args: ['-p', 'first ' + 'long '.repeat(400), '--session-id', sessionId], replies: [say('one'), say('<summary>S</summary>'), say('two')], then: [['-p', '/compact keep names', '--resume', sessionId], ['-p', 'second', '--resume', sessionId]], exit: 0, requests: 3 },
  { name: 'compact-parameters', differs: [...counts(6), 'stdout[9].usage.input_tokens', 'stdout[9].usage.output_tokens'], args: ['-p', 'first ' + 'long '.repeat(400), '--session-id', sessionId], provider: gpt, replies: [
    { body: responses.start() + responses.text(0, 'one') + responses.end() },
    { body: responses.start() + responses.text(0, '<summary>S</summary>') + responses.end() },
  ], then: [['-p', '/compact', '--resume', sessionId, '--reasoning-effort', 'low', '--max-output-tokens', '1000']], exit: 0, requests: 2 },
  { name: 'compact-nothing', args: ['-p', '/compact'], replies: [hello], exit: 0, requests: 0 },
  { name: 'thinking-no-budget', differs: ['stderr'], args: ['-p', 'hi', '--thinking', 'enabled'], replies: [hello], exit: 1, requests: 0 },
  // ---- hooks
  { name: 'hooks_command-inputs', unordered: true, args: hooked, settings: hooks(Object.fromEntries(['SessionStart', 'UserPromptSubmit', 'PreToolUse', 'PostToolUse', 'PostToolUseFailure', 'PermissionRequest', 'Stop', 'SessionEnd'].map((e) => [e, [sh('cat')]]))), replies: [
    use(['Bash', { command: 'echo a' }]), use(['Read', { file_path: '<ws>/none' }]), use(['Bash', { command: 'npm publish' }]), say('done')], exit: 0, requests: 4 },
  { name: 'hooks_command-outputs', unordered: true, args: hooked, settings: { hooks: {
    ...hooks({
      SessionStart: [sh('echo start text'), out('SessionStart', { additionalContext: 'start ctx' })],
      PreToolUse: [out('PreToolUse', { additionalContext: 'pre ctx' }), { ...sh('echo no way >&2; exit 2'), if: 'Bash(echo two*)' }],
      PostToolUse: [sh('echo post text'), out('PostToolUse', { additionalContext: 'post ctx' }, { decision: 'block', reason: 'post why' }), sh('echo oops >&2; exit 3')],
      Stop: [sh(`grep -q '"stop_hook_active":true' && exit 0; echo go on >&2; exit 2`)],
    }).hooks,
    // Both QC and zoder deliver parallel UserPromptSubmit reminders in completion order.
    UserPromptSubmit: [{ sequential: true, hooks: [sh('echo prompt text'), out('UserPromptSubmit', { additionalContext: 'prompt ctx' })] }],
  } }, replies: [use(['Bash', { command: 'echo one' }]), use(['Bash', { command: 'echo two' }]), say('one'), say('two')], exit: 0, requests: 4 },
  { name: 'hooks_command-prompt-blocked', args: ['-p', 'hi'], settings: hooks({ UserPromptSubmit: [sh('echo denied >&2; exit 2')] }), differs: ['stderr'], replies: [hello], exit: 1, requests: 0 },
  { name: 'hooks_command-prompt-stopped', args: ['-p', 'hi'], settings: hooks({ UserPromptSubmit: [json({ continue: false, stopReason: 'enough' })] }), replies: [hello], exit: 1, requests: 0 },
  { name: 'hooks_command-stop', args: ['-p', 'hi'], settings: hooks({ Stop: [json({ continue: false, stopReason: 'enough', decision: 'block', reason: 'r' })] }), replies: [hello], exit: 0, requests: 1 },
  { name: 'hooks_command-after-stop', args: ['-p', 'hi', '--session-id', sessionId], settings: hooks({ PostToolUse: [json({ continue: false, stopReason: 'enough' })] }), replies: [use(['Bash', { command: 'echo a' }]), hello], then: [['-p', 'more', '--resume', sessionId]], exit: 0, requests: 2 },
  { name: 'hooks_command-replace', args: ['-p', 'hi'], settings: hooks({
    PreToolUse: [out('PreToolUse', { updatedInput: { command: 'echo changed' }, permissionDecision: 'allow' })],
    PostToolUse: [out('PostToolUse', { updatedToolOutput: { a: [1, 'two'] } })],
  }), replies: [use(['Bash', { command: 'npm publish' }]), hello], exit: 0 },
  { name: 'hooks_command-schema', args: ['-p', 'hi'], settings: hooks({ PreToolUse: [json({ decision: 3 })], PostToolUse: [json({ decision: 3 })] }), replies: [use(['Bash', { command: 'ls' }]), hello], exit: 0 },
  // The hook of a formatter changes what the tool wrote; the second Write knows that.
  { name: 'hooks_command-formatter', args: ['-p', 'hi', '--yolo'], settings: { hooks: { PostToolUse: [{ matcher: 'Write|Edit', hooks: [sh('grep -q same f || echo tail >> f')] }] } }, replies: [
    use(['Write', { file_path: '<ws>/f', content: 'one\n' }]), use(['Edit', { file_path: '<ws>/f', old_string: 'one', new_string: 'two' }]), use(['Write', { file_path: '<ws>/f', content: 'same\n' }]), use(['Edit', { file_path: '<ws>/f', old_string: 'same', new_string: 'same 2' }]), hello], exit: 0, requests: 5 },
  { name: 'hooks_command-formatter-removes', args: ['-p', 'hi', '--yolo'], settings: hooks({ PostToolUse: [sh('rm -f f')] }), replies: [use(['Write', { file_path: '<ws>/f', content: 'one\n' }]), hello], exit: 0 },
  { name: 'hooks_command-diagnostics', args: ['-p', 'hi'], differs: ['stderr'], settings: { hooks: { Nope: [], PreToolUse: [{ hooks: [{ type: 'zzz' }, { type: 'command' }] }, {}], Stop: 3, FileChanged: [{ hooks: [{ type: 'command', command: 'true' }] }] } }, replies: [hello], exit: 0 },
  { name: 'hooks_command-order', unordered: true, args: hooked, files: { '.qoder/settings.json': JSON.stringify(hooks({ PreToolUse: [out('PreToolUse', { additionalContext: 'project' })] })), '.qoder/settings.local.json': JSON.stringify(hooks({ PreToolUse: [out('PreToolUse', { additionalContext: 'local' })] })) }, differs: ['stderr'],
    settings: { hooks: { PreToolUse: [{ matcher: 'Bash|Read', sequential: true, hooks: [out('PreToolUse', { additionalContext: 'user' }), out('PreToolUse', { additionalContext: 'user' })] }, { matcher: 'Write', hooks: [out('PreToolUse', { additionalContext: 'never' })] }] } }, replies: [use(['Bash', { command: 'ls' }]), hello], exit: 0 },
  { name: 'hooks_command-env', args: ['-p', 'hi', '--yolo'], settings: hooks({ SessionStart: [sh('echo "export FROM_HOOK=yes" > "$QODER_ENV_FILE"')] }), replies: [use(['Bash', { command: 'echo "$FROM_HOOK"' }]), hello], exit: 0 },
  { name: 'hooks_command-off', args: ['-p', 'hi', '--headless-fast-hooks'], differs: ['stderr'], settings: hooks({ UserPromptSubmit: [sh('exit 2')] }), replies: [hello], exit: 0 },
  { name: 'hooks_command-compact', unordered: true, differs: [...counts(4), 'stdout[7].usage.input_tokens', 'stdout[7].usage.output_tokens'], args: ['-p', 'first ' + 'long '.repeat(400), '--session-id', sessionId], settings: hooks({ PreCompact: [out('PreCompact', { additionalContext: 'pre ctx' })], SessionStart: [sh('echo again')] }), replies: [say('one'), say('<summary>S</summary>'), say('two')], then: [['-p', '/compact', '--resume', sessionId], ['-p', 'second', '--resume', sessionId]], exit: 0, requests: 3 },
  { name: 'hooks_http-prompt', differs: [1, 3, 4].flatMap((i) => [`request[${i}].headers.session-id`, `request[${i}].body.messages[0].content`, `request[${i}].body.messages[1].content`]), args: ['-p', 'hi'], settings: hooks({ Stop: [{ type: 'prompt', prompt: 'Done?' }] }), replies: [say('one'), say('{"ok": false, "reason": "not yet"}'), say('two'), say('nonsense'), say('{"ok": true}')], exit: 0, requests: 5 },
  { name: 'hooks_http-refused', args: hooked, unordered: true, settings: { ...hooks({ PreToolUse: [{ type: 'http', url: 'http://127.0.0.1:9/x' }, { type: 'http', url: 'ftp://x/' }] }), allowedHttpHookUrls: ['http://localhost'] }, replies: [use(['Bash', { command: 'echo a' }]), hello], differs: ['stderr'], exit: 0 },
  { name: 'hooks_http-allowed-merge', args: hooked, unordered: true, files: { '.qoder/settings.json': JSON.stringify({ allowedHttpHookUrls: ['http://project-only.example/*'] }) },
    settings: { ...hooks({ PreToolUse: [{ type: 'http', url: 'http://<mock>/_hook/deny' }] }), allowedHttpHookUrls: ['http://<mock>/_hook/*'] },
    replies: [use(['Bash', { command: 'echo a' }]), hello], differs: ['stderr'], exit: 0, requests: 2 },
  { name: 'hooks_http-allowed-neither', args: hooked, unordered: true, files: { '.qoder/settings.json': JSON.stringify({ allowedHttpHookUrls: ['http://project-only.example/*'] }) },
    settings: { ...hooks({ PreToolUse: [{ type: 'http', url: 'http://<mock>/_hook/deny' }] }), allowedHttpHookUrls: ['http://user-only.example/*'] },
    replies: [use(['Bash', { command: 'echo a' }]), hello], differs: ['stderr'], exit: 0, requests: 2 },
  { name: 'hooks_agent-pretool', args: ['-p', 'hi', '--yolo'], files: { a: 'alpha\n' }, settings: { hooks: { PreToolUse: [{ matcher: 'Bash', hooks: [{ type: 'agent', prompt: 'agent:hook-deny check', if: 'Bash(echo blocked*)' }] }] } },
    replies: [use(['Bash', { command: 'echo blocked' }]), use(['Bash', { command: 'echo allowed' }]), use(['Read', { file_path: '<ws>/a' }]), hello],
    agents: { 'hook-deny': [use(['StructuredOutput', { ok: false, reason: 'blocked by agent' }])] }, differs: ['stderr', 'request[4].body.shared_tools'], exit: 0, requests: 5 },
  { name: 'hooks_agent-pretool-tools', args: ['-p', 'hi', '--yolo'], files: { a: 'alpha\n' }, settings: { hooks: { PreToolUse: [{ matcher: 'Bash', hooks: [{ type: 'agent', prompt: 'agent:hook-read check', tools: ['Read'] }] }] } },
    replies: [use(['Bash', { command: 'echo verified' }]), hello],
    agents: { 'hook-read': [use(['Read', { file_path: '<ws>/a' }]), use(['StructuredOutput', { ok: true }])] }, differs: ['stderr'], exit: 0, requests: 4 },
  { name: 'hooks_agent-stop', args: ['-p', 'hi', '--yolo'], settings: hooks({ Stop: [{ type: 'agent', prompt: 'agent:hook-stop check', tools: ['Read'] }] }),
    replies: [say('first'), say('second')],
    agents: { 'hook-stop': [use(['StructuredOutput', { ok: false, reason: 'add tests' }]), use(['StructuredOutput', { ok: true }])] }, differs: ['stderr'], exit: 0, requests: 4 },
  { name: 'hooks_agent-defer', args: ['-p', 'hi', '--yolo'], settings: { hooks: { PreToolUse: [{ matcher: 'Bash', hooks: [{ type: 'agent', prompt: 'agent:hook-defer check', tools: ['Read'] }] }] } },
    replies: [use(['Bash', { command: 'echo deferred' }]), hello],
    agents: { 'hook-defer': [say('forgot to call StructuredOutput')] }, differs: ['stderr'], exit: 0, requests: 3 },
  { name: 'hooks_agent-async', args: ['-p', 'hi', '--yolo'], settings: { hooks: { PreToolUse: [{ matcher: 'Bash', async: true, hooks: [{ type: 'agent', prompt: 'agent:hook-async check', tools: ['Read'] }] }] } },
    replies: [use(['Bash', { command: 'sleep 0.3; echo async-ok' }]), hello],
    agents: { 'hook-async': [use(['StructuredOutput', { ok: false, reason: 'background only' }])] }, differs: ['stderr'], exit: 0, requests: 3 },
  { name: 'hooks_agent-prompt-blocked', args: ['-p', 'hi'], settings: hooks({ UserPromptSubmit: [{ type: 'agent', prompt: 'agent:hook-deny check' }] }),
    replies: [hello], agents: { 'hook-deny': [use(['StructuredOutput', { ok: false, reason: 'blocked by agent' }])] }, differs: ['stderr', 'request[0].body.shared_tools'], exit: 1, requests: 1 },
  { name: 'hooks_agent-off-disable-all', args: ['-p', 'hi', '--yolo'], settings: { disableAllHooks: true, hooks: { PreToolUse: [{ matcher: 'Bash', hooks: [{ type: 'agent', prompt: 'check' }] }] } }, replies: [use(['Bash', { command: 'echo ran' }]), hello], differs: ['stderr'], exit: 0, requests: 2 },
  { name: 'hooks_agent-off-config', args: ['-p', 'hi', '--yolo'], settings: { hooksConfig: { enabled: false }, hooks: { PreToolUse: [{ matcher: 'Bash', hooks: [{ type: 'agent', prompt: 'check' }] }] } }, replies: [use(['Bash', { command: 'echo ran' }]), hello], differs: ['stderr'], exit: 0, requests: 2 },
  { name: 'hooks_agent-off-fast', args: ['-p', 'hi', '--yolo', '--headless-fast-hooks'], settings: { hooks: { PreToolUse: [{ matcher: 'Bash', hooks: [{ type: 'agent', prompt: 'check' }] }] } }, replies: [use(['Bash', { command: 'echo ran' }]), hello], differs: ['stderr'], exit: 0, requests: 2 },
  // ---- MCP servers
  { name: 'mcp_stdio', args: ['-p', 'hi', '--yolo'], settings: { ...eager, mcpServers: { fake: fake('instructions=Use the fake.\nIt is good.') } }, replies: [
    use(['mcp__fake__echo', { text: 'hey' }], ['mcp__fake__add', { a: '2', b: 3, list: ['4'] }], ['mcp__fake__odd_keys', { a_b: 'x' }]),
    use(['mcp__fake__fail', {}], ['mcp__fake__refuse', {}], ['mcp__fake__empty', {}], ['mcp__fake__add', { a: 'x' }], ['mcp__fake__none', {}]), hello], exit: 0, requests: 3 },
  { name: 'mcp_stdio-content', args: ['-p', 'hi', '--yolo'], settings: { ...eager, mcpServers: { fake: fake('modern', 'names=structured,picture,mixed,big') } }, replies: [
    use(['mcp__fake__structured', {}]), use(['mcp__fake__picture', {}]), use(['mcp__fake__mixed', {}]), use(['mcp__fake__big', {}]), use(['mcp__fake__big', { json: true }]), hello], exit: 0, requests: 6 },
  ...[
    { name: 'chat', provider: {}, replies: [use(['mcp__fake__picture', {}], ['mcp__fake__structured', {}]), hello] },
    { name: 'claude', provider: claude, replies: [{ body: messages.start() + messages.tool(0, 'c1', 'mcp__fake__structured', '{}') + messages.end('tool_use') }, { body: messages.start() + messages.text(0, 'hi') + messages.end() }] },
    { name: 'gpt', provider: gpt, replies: [{ body: responses.start() + responses.tool(0, 'c1', 'mcp__fake__structured', '{}') + responses.end() }, { body: responses.start() + responses.text(0, 'hi') + responses.end() }] },
    { name: 'gemini', provider: google, replies: [{ body: gemini.parts([{ functionCall: { name: 'mcp__fake__structured', args: {} } }], 'STOP') }, { body: gemini.parts([{ text: 'hi' }], 'STOP') }] },
  ].map((x): Scenario => ({
    name: `mcp_picture-${x.name}`, args: ['-p', 'hi', '--yolo'], settings: { ...eager, mcpServers: { fake: fake('names=picture,structured') } }, exit: 0, requests: 2,
    differs: x.name === 'gemini' ? ['stdout[1].message.content[0].id', 'stdout[2].message.content[0].tool_use_id'] : [],
    provider: { ...x.provider, models: [{ model: 'm1', capabilities: { vision: true } }] }, replies: x.replies,
  })),
  { name: 'mcp_stdio-refused', args: hooked, settings: { ...eager, permissions: { allow: ['mcp__a__echo'], deny: ['mcp__a__add'] }, mcpServers: { a: fake('names=echo,add,fail'), b: fake('names=echo') } }, replies: [use(['mcp__a__echo', { text: 'x' }]), use(['mcp__b__echo', { text: 'x' }]), hello], exit: 0 },
  { name: 'mcp_stdio-changed', args: ['-p', 'hi', '--yolo'], settings: { ...eager, ...hooks({ PreToolUse: [out('PreToolUse', { updatedInput: {}, permissionDecision: 'allow' })] }), mcpServers: { fake: fake('names=structured,picture,mixed') } }, replies: [use(['mcp__fake__structured', {}], ['mcp__fake__picture', {}], ['mcp__fake__mixed', {}]), hello], exit: 0 },
  { name: 'mcp_stdio-limit', args: ['-p', 'hi', '--yolo'], env: { QODER_CLI_MAX_MCP_OUTPUT_TOKENS: '100' }, settings: { ...eager, mcpServers: { fake: fake('names=echo') } }, replies: [use(['mcp__fake__echo', { text: 'some words '.repeat(100) }]), hello], exit: 0 },
  { name: 'mcp_multimodal-batch-budget', args: ['-p', 'hi', '--yolo'], provider: visionModel,
    differs: ['stdout[7].message.content[0].content[0].text', 'request[1].body.messages[3].content[0].text'],
    settings: { ...eager, mcpServers: { fake: fake('multimodal-budget', 'names=big_image,picture') } },
    replies: [
      use(
        ['mcp__fake__big_image', { n: 45050, tag: 'A' }],
        ['mcp__fake__big_image', { n: 45040, tag: 'B' }],
        ['mcp__fake__big_image', { n: 45030, tag: 'C' }],
        ['mcp__fake__big_image', { n: 45020, tag: 'D' }],
        ['mcp__fake__big_image', { n: 45010, tag: 'E' }],
        ['mcp__fake__picture', {}],
      ),
      hello,
    ],
    exit: 0, requests: 2,
    zigCheck: (zig) => {
      const errs: string[] = [];
      const parts = zig.stdout[7]?.message?.content?.[0]?.content;
      if (!Array.isArray(parts) || parts.length !== 2) {
        errs.push(`expected spilled call 0 stdout content array of 2 blocks, got ${JSON.stringify(parts)}`);
      } else {
        if (!String(parts[0]?.text ?? '').startsWith('<persisted-output>\n')) {
          errs.push(`expected call 0 text to be spilled with <persisted-output>, got ${JSON.stringify(String(parts[0]?.text ?? '').slice(0, 80))}`);
        }
        if (parts[1]?.type !== 'image') errs.push(`expected call 0 image block preserved, got ${JSON.stringify(parts[1])}`);
      }
      const reqContent = zig.requests[1]?.body?.messages?.[3]?.content;
      if (!Array.isArray(reqContent) || reqContent.length !== 2) {
        errs.push(`expected request[1] call 0 tool message array of 2 blocks, got ${JSON.stringify(reqContent)}`);
      } else {
        if (!String(reqContent[0]?.text ?? '').startsWith('<persisted-output>\n')) {
          errs.push(`expected request[1] call 0 text block to start with <persisted-output>, got ${JSON.stringify(String(reqContent[0]?.text ?? '').slice(0, 80))}`);
        }
        if (reqContent[1]?.type !== 'image_url') {
          errs.push(`expected request[1] call 0 image_url block preserved, got ${JSON.stringify(reqContent[1])}`);
        }
      }
      return errs;
    } },
  { name: 'mcp_stdio-broken', args: ['-p', 'hi', '--yolo'], differs: ['stderr', 'stdout[2].message.content[0].content', 'request[1].body.messages[3].content', 'request[1].body.mcp_tools'], settings: { ...eager, mcpServers: { crash: fake('crash'), gone: { command: '/no/such/program' }, off: { ...fake(), disabled: true }, fine: fake('names=die,echo') } }, replies: [use(['mcp__fine__die', {}]), hello], exit: 0 },
  { name: 'mcp_lazy', args: ['-p', 'hi', '--yolo'], settings: { mcpServers: { fake: { ...fake('names=echo,add,odd keys,fail,later'), description: 'Does things' }, 'other one': fake('names=echo,slow', 'instructions=Other instructions') } }, replies: [
    use(['mcp_list', {}], ['mcp_list', { keyword: 'echo', includeDescription: true }], ['mcp_list', { server: 'other one' }], ['mcp_list', { keyword: 'add numbers', limit: 1 }]),
    use(['mcp_get', { toolName: 'mcp__fake__odd_keys' }], ['mcp_get', { toolName: 'mcp__fake__ech' }]),
    use(['mcp_call', { toolName: 'mcp__fake__echo', arguments: { text: 'lazy' } }], ['mcp_call', { toolName: 'mcp__fake__echo' }], ['mcp_call', { toolName: 'nope' }], ['mcp_call', { toolName: 'mcp__fake__fail' }]), hello], exit: 0, requests: 4,
    zigCheck: (zig) => {
      const names = (zig.requests[0]?.mcp_meta_tools ?? []).map((t: any) => t.function?.name);
      return JSON.stringify(names) === JSON.stringify(['mcp_call', 'mcp_get', 'mcp_list']) ? [] : [`expected mcp_meta_tools in request[0], got ${JSON.stringify(names)}`];
    } },
  { name: 'mcp_visibility-lazy', args: ['-p', 'hi', '--yolo'], settings: { permissions: { allow: ['mcp__fake__app_only', 'mcp__fake__bad_vis'] }, mcpServers: { fake: fake('visibility', 'names=echo,app_only,bad_vis,model_both,vis_toggle') } }, replies: [
    use(['mcp_list', {}], ['mcp_get', { toolName: 'mcp__fake__app_only' }], ['mcp_get', { toolName: 'mcp__fake__bad_vis' }], ['mcp_get', { toolName: 'mcp__fake__model_both' }]),
    use(['mcp_call', { toolName: 'mcp__fake__app_only', arguments: {} }], ['mcp_call', { toolName: 'mcp__fake__bad_vis', arguments: {} }], ['mcp_call', { toolName: 'mcp__fake__model_both', arguments: {} }]),
    use(['mcp_call', { toolName: 'mcp__fake__vis_toggle', arguments: {} }]),
    use(['mcp_list', {}], ['mcp_call', { toolName: 'mcp__fake__app_only', arguments: {} }], ['mcp_call', { toolName: 'mcp__fake__model_both', arguments: {} }]),
    hello], exit: 0, requests: 5 },
  { name: 'mcp_visibility-eager', args: ['-p', 'hi', '--yolo'], settings: { ...eager, permissions: { allow: ['mcp__fake__app_only', 'mcp__fake__bad_vis'] }, mcpServers: { fake: fake('visibility', 'names=echo,app_only,bad_vis,model_both') } }, replies: [
    use(['mcp__fake__app_only', {}], ['mcp__fake__bad_vis', {}], ['mcp__fake__model_both', {}]), hello], exit: 0, requests: 2 },
  { name: 'mcp_visibility-same-reply-lazy', args: ['-p', 'hi', '--yolo'], settings: { mcpServers: { fake: fake('visibility', 'names=echo,model_both,vis_toggle') } }, replies: [
    use(['mcp_call', { toolName: 'mcp__fake__vis_toggle', arguments: {} }], ['mcp_list', {}], ['mcp_get', { toolName: 'mcp__fake__model_both' }], ['mcp_call', { toolName: 'mcp__fake__model_both', arguments: {} }], ['mcp_call', { toolName: 'mcp__fake__echo', arguments: { text: 'ok' } }]),
    hello], exit: 0, requests: 2 },
  { name: 'mcp_visibility-same-reply-eager', differs: ['stdout[5].message.content[0].content', 'stdout[5].message.content[0].is_error', 'stdout[5].tool_use_result', 'request[1].body.messages[4].content'], args: ['-p', 'hi', '--yolo'], settings: { ...eager, mcpServers: { fake: fake('visibility', 'names=echo,model_both,vis_toggle') } }, replies: [
    use(['mcp__fake__vis_toggle', {}], ['mcp__fake__model_both', {}], ['mcp__fake__echo', { text: 'ok' }]),
    hello], exit: 0, requests: 2,
    zigCheck: (zig) => {
      const out: string[] = [];
      const text = JSON.stringify(zig.stdout);
      if (text.includes('called model_both')) out.push('hidden eager tool still executed in same reply');
      if (!text.includes('Tool \\"mcp__fake__model_both\\" not found.')) out.push('missing not-found error for hidden eager tool');
      if (!text.includes('"ok"')) out.push('sibling visible tool did not execute');
      return out;
    } },
  { name: 'mcp_visibility-subagent-fg', differs: ['stdout[5].description', 'stdout[8].description', 'stdout[10].description', 'stdout[12].description', 'stdout[14].description', 'request[2].body.messages[1].content', 'request[3].body.messages[1].content', 'request[3].body.messages[3].content', 'request[4].body.messages[1].content', 'request[4].body.messages[3].content'], args: ['-p', 'hi', '--yolo'], settings: { mcpServers: { fake: fake('visibility', 'names=echo,model_both,vis_toggle') } }, replies: [
    use(agent('work')), hello], agents: { work: [
    use(['mcp_call', { toolName: 'mcp__fake__vis_toggle', arguments: {} }]),
    use(['mcp_list', {}], ['mcp_get', { toolName: 'mcp__fake__model_both' }], ['mcp_call', { toolName: 'mcp__fake__model_both', arguments: {} }], ['mcp_call', { toolName: 'mcp__fake__echo', arguments: { text: 'ok' } }]),
    say('done')] }, exit: 0, requests: 5,
    zigCheck: (zig) => {
      const out: string[] = [];
      const text = JSON.stringify(zig.stdout);
      if (text.includes('called model_both')) out.push('hidden tool executed inside foreground subagent');
      if (!text.includes('MCP tool \\"mcp__fake__model_both\\" not found.')) out.push('mcp_get did not report hidden tool not found');
      if (!text.includes('No connected MCP server offers a tool named mcp__fake__model_both.')) out.push('mcp_call did not refuse hidden tool');
      return out;
    } },
  { name: 'mcp_visibility-subagent-bg', unordered: true, differs: ['stdout[20]', 'stdout[21].description', 'stdout[22].description', 'stdout[23]', 'stdout[24]', 'stdout[25]', 'request[2].body.messages[5].content', 'request[3].body.messages[1].content', 'request[4].body.messages[1].content', 'request[4].body.messages[3].content', 'request[5].body.messages[1].content', 'request[5].body.messages[3].content'], args: ['-p', 'hi', '--yolo'], settings: { mcpServers: { fake: fake('visibility', 'names=echo,model_both,vis_toggle') } }, replies: [
    use(later('work')), hello, say('seen')], agents: { work: [
    { ...use(['mcp_call', { toolName: 'mcp__fake__vis_toggle', arguments: {} }]), delay: 400 },
    use(['mcp_list', {}], ['mcp_get', { toolName: 'mcp__fake__model_both' }], ['mcp_call', { toolName: 'mcp__fake__model_both', arguments: {} }], ['mcp_call', { toolName: 'mcp__fake__echo', arguments: { text: 'ok' } }]),
    say('done')] }, exit: 0, requests: 6,
    zigCheck: (zig) => {
      const out: string[] = [];
      const text = JSON.stringify(zig.stdout);
      if (text.includes('called model_both')) out.push('hidden tool executed inside background subagent');
      if (!text.includes('MCP tool \\"mcp__fake__model_both\\" not found.')) out.push('mcp_get did not report hidden tool not found');
      if (!text.includes('No connected MCP server offers a tool named mcp__fake__model_both.')) out.push('mcp_call did not refuse hidden tool');
      return out;
    } },
  { name: 'mcp_visibility-subagent-own', differs: ['stderr', 'stdout[7].description', 'stdout[11].message.content[0].content', 'stdout[11].message.content[0].is_error', 'stdout[11].tool_use_result', 'request[1].body.mcp_tools', 'request[3].body.messages[4].content', 'request[4].body.messages[4].content'], args: ['-p', 'hi', '--yolo'], settings: eager, files: { '.qoder/agents/own.md': md('name: own\ndescription: Own\ntools: Read\nmcpServers:\n  - own:\n      command: python3\n      args: ["<fixtures>/mcp/server.py", "visibility", "names=echo,model_both,vis_toggle"]', 'You are own.') },
    replies: [use(agent('work', { subagent_type: 'own' })), hello], agents: { work: [
      use(['mcp__own__vis_toggle', {}], ['mcp__own__model_both', {}], ['mcp__own__echo', { text: 'ok' }]),
      use(['mcp__own__model_both', {}]),
      say('done')] }, exit: 0, requests: 5,
    zigCheck: (zig) => {
      const out: string[] = [];
      const text = JSON.stringify(zig.stdout);
      if (text.includes('called model_both')) out.push('hidden tool of agent own server executed');
      if (!text.includes('Tool \\"mcp__own__model_both\\" not found.')) out.push('missing not-found error for hidden tool of agent own server');
      return out;
    } },
  { name: 'mcp_lazy-unicode-search', args: ['-p', 'hi', '--yolo'], settings: { mcpServers: { fake: fake('unicode', 'names=echo,résumé_lookup') } }, replies: [
    use(['mcp_list', { keyword: 'RÉSUMÉ' }], ['mcp_list', { keyword: 'ÜBERBLICK' }], ['mcp_list', { keyword: 'ПРИВЕТ' }]), hello], exit: 0, requests: 2 },
  { name: 'mcp_call-hidden-no-leak', args: ['-p', 'hi'], differs: ['stderr', 'stdout', 'request[0].body.messages[1].content', 'request[1].body.messages'], settings: { tools: { exclude: ['mcp__fake__echo'] }, permissions: { deny: ['mcp__fake__add'] }, mcpServers: { fake: fake('names=echo,add,fail') } }, replies: [
    use(['mcp_call', { toolName: 'mcp__fake__echo', arguments: {} }], ['mcp_call', { toolName: 'mcp__fake__add', arguments: {} }], ['mcp_call', { toolName: 'mcp__fake__fail', arguments: {} }]), hello], exit: 0, requests: 2,
    zigCheck: (zig) => {
      const text = JSON.stringify(zig.stdout);
      const out: string[] = [];
      if (text.includes('tool parameter validation failed')) out.push('hidden tool leaked parameter validation error');
      if (!text.includes('No connected MCP server offers a tool named mcp__fake__echo.')) out.push('excluded tool missing unknown-tool refusal');
      if (!text.includes('No connected MCP server offers a tool named mcp__fake__add.')) out.push('denied tool missing unknown-tool refusal');
      return out;
    } },
  { name: 'mcp_lazy-mixed', args: hooked, settings: { ...hooks({ PreToolUse: [{ ...sh('cat'), if: 'mcp__a__*' }], PostToolUse: [sh('cat')] }), permissions: { allow: ['mcp__a'] }, mcpServers: { a: { ...fake('names=echo,add'), toolOverrides: { echo: { alwaysLoad: true } } }, b: fake('names=echo') } }, unordered: true, replies: [
    use(['mcp_call', { toolName: 'mcp__a__add', arguments: { a: 1, b: 2 } }]), use(['mcp_call', { toolName: 'mcp__b__echo', arguments: { text: 'x' } }]), hello], exit: 0 },
  { name: 'mcp_lazy-many', args: ['-p', 'hi', '--yolo'], settings: { mcpServers: { big: fake('many=400', 'instructions=' + 'words and '.repeat(600)), small: fake('names=echo') } }, replies: [hello], exit: 0 },
  { name: 'mcp_prompt', args: ['-p', '/mcp__t__hi', '--yolo'], settings: { ...eager, mcpServers: { t: fake('prompts', 'names=echo') } }, differs: ['stderr', 'request[0].body.messages[1].content[7].text'], replies: [say('MCP-PROMPT-OK')], exit: 0, requests: 1 },
  { name: 'mcp_prompt-args', args: ['-p', '/mcp__t__greet --greeting="Hey there" "Ada Lovelace"', '--yolo'], settings: { ...eager, mcpServers: { t: fake('prompts', 'names=echo') } }, differs: ['stderr', 'request[0].body.messages[1].content[7].text'], replies: [hello], exit: 0, requests: 1 },
  { name: 'mcp_prompt-missing-arg', args: ['-p', '/mcp__t__pair one', '--yolo'], settings: { ...eager, mcpServers: { t: fake('prompts', 'names=echo') } }, differs: ['stderr'], replies: [hello], exit: 1, requests: 0 },
  { name: 'mcp_prompt-error', args: ['-p', '/mcp__t__fail', '--yolo'], settings: { ...eager, mcpServers: { t: fake('prompts', 'names=echo') } }, differs: ['stderr'], replies: [hello], exit: 1, requests: 0 },
  // ---- skills
  { name: 'skills', args: ['-p', 'hi', '--yolo'], files: skillFiles, settings: { skillOverrides: { over: 'name-only', offed: 'off' }, mcpServers: { fake: fake('names=echo', 'instructions=Use it') } }, differs: ['stderr'], replies: [
    use(['Skill', { skill: 'release', args: '1.2 "x y"' }]), use(['Skill', { skill: 'plain' }]), use(['Skill', { skill: 'nope' }]), use(['Read', { file_path: '<ws>/src/a.ts' }]), use(['Skill', { skill: 'scoped' }]),
    use(['Skill', { skill: 'hidden' }], ['Skill', { skill: 'offed' }], ['Skill', { skill: '/plain' }], ['Skill', { skill: 'git:commit' }], ['Skill', {}]), hello], exit: 0, requests: 7 },
  { name: 'skills-permission', args: hooked, unordered: true, files: skillFiles, settings: { ...hooks({ PreToolUse: [sh('cat')], PostToolUse: [sh('cat')], PostToolUseFailure: [sh('cat')] }), permissions: { allow: ['Skill(tool)'] } }, differs: ['stderr'], replies: [
    use(['Skill', { skill: 'release' }]), use(['Skill', { skill: 'tool' }]), use(['Bash', { command: 'npm publish' }]), use(['Skill', { skill: 'denied' }]), hello], exit: 0 },
  { name: 'skills-slash', args: ['-p', '/release 1.2 b', '--include-hook-events', '--yolo'], unordered: true, files: skillFiles, differs: ['stderr'], settings: hooks({ PreToolUse: [sh('cat')], PostToolUse: [sh('cat')], UserPromptSubmit: [sh('cat')] }), replies: [hello], exit: 0 },
  // Run from its source, QC does not know its own variables in these files.
  { name: 'skills-slash-builtin', args: ['-p', '/skill-creator'], differs: ['request[0].body.messages[1].content[6].text'], replies: [hello], exit: 0 },
  { name: 'skills-slash-output', args: ['-p', '/bad', '--yolo'], files: { '.qoder/skills/bad/SKILL.md': md('allowed-tools: Bash(echo *)', 'x !`echo out; echo err >&2; exit 3` y\n```!\necho "$PWD"\n```') }, replies: [hello], exit: 0 },
  { name: 'skills-slash-denied', args: ['-p', '/denied'], files: skillFiles, differs: ['stderr'], replies: [hello], exit: 1, requests: 0 },
  { name: 'skills-slash-close', args: ['-p', '/relase now'], files: skillFiles, differs: ['stderr'], replies: [hello], exit: 0 },
  { name: 'skills-slash-hidden', args: ['-p', '/hidden'], files: skillFiles, differs: ['stderr'], replies: [hello], exit: 0 },
  { name: 'skills-only', args: ['-p', 'hi', '--enable-builtin-skills', 'hook-config,skill-creator', '--setting-sources', 'user', '--add-dir', '<ws>/more'], files: { ...skillFiles, 'more/.qoder/skills/added/SKILL.md': 'Added' }, differs: ['stderr'], replies: [hello], exit: 0 },
  { name: 'skills-window', args: ['-p', 'hi', '--context-window', '4000'], files: Object.fromEntries([...'abcdefgh'].map((n) => [`.qoder/skills/${n}/SKILL.md`, md(`description: ${`about ${n} `.repeat(30)}`, 'x')])), differs: ['stderr'], replies: [hello], exit: 0 },
  { name: 'skills-resume', args: ['-p', 'hi', '--session-id', sessionId], files: { '.qoder/skills/one/SKILL.md': 'One' }, settings: { mcpServers: { fake: fake('names=echo', 'instructions=Use it') } }, replies: [say('one'), say('two')], then: [['-p', 'more', '--resume', sessionId]], exit: 0, requests: 2 },
  // ---- agents
  // The state of the repository is that of the moment when the agent starts.
  { name: 'subagent-foreground', args: ['-p', 'hi', '--yolo'], env: { QODER_EXPOSE_TOKEN_USAGE: '1' }, files: { 'AGENTS.md': 'Be kind.\n', a: 'alpha\n', '.qoder/skills/one/SKILL.md': 'One' }, setup: git('git add . && git commit -qm init'),
    replies: [use(['Bash', { command: 'echo x > new', description: 'Write' }]), use(agent('look')), hello], agents: { look: [talk('looking', ['Read', { file_path: '<ws>/a' }]), say('found it')] }, exit: 0, requests: 5 },
  { name: 'subagent-foreground-bare', args: ['-p', 'hi'], files: { 'AGENTS.md': 'Be kind.\n' }, setup: git('git add . && git commit -qm init'), replies: [use(agent('look', { subagent_type: 'explore' })), use(agent('plan', { subagent_type: 'Plan' })), hello], agents: { look: [say('here')], plan: [say('so')] }, exit: 0, requests: 5 },
  { name: 'subagent-foreground-own', args: ['-p', 'hi'], files: { a: 'alpha\n', '.qoder/agents/one.md': md('name: one\ndescription: Reads\ntools: Read, Bash, Nope\ndisallowedTools: Bash\nmaxTurns: 1', 'You read.'), '~/.qoder/agents/deep/two.md': md('name: two\ndescription: Two\npermissionMode: accept-edits', 'You write.') },
    replies: [use(agent('read', { subagent_type: 'one' })), use(agent('write', { subagent_type: 'two' })), hello], agents: { read: [talk('partly', ['Read', { file_path: '<ws>/a' }])], write: [use(['Write', { file_path: '<ws>/b', content: 'x\n' }]), say('done')] }, exit: 0, requests: 6 },
  { name: 'subagent-foreground-refused', args: ['-p', 'hi', '--include-hook-events'], settings: { permissions: { deny: ['Agent(Plan)'] }, ...hooks({ PreToolUse: [sh('echo pre')], PostToolUseFailure: [sh('echo failed')] }) }, differs: ['stderr'],
    replies: [use(agent('x', { subagent_type: 'nope' })), use(['Agent', { prompt: 'x' }]), use(agent('x', { isolation: 'other' })), use(agent('x', { subagent_type: 'Plan' })), use(agent('x', { subagent_type: 'fork' })), hello], agents: { x: [say('never')] }, exit: 0, requests: 6 },
  { name: 'subagent-foreground-failed', unordered: true, args: ['-p', 'hi', '--include-hook-events'], env: { QODER_EXPOSE_TOKEN_USAGE: '1' }, settings: hooks({ PostToolUse: [sh('echo ok')], PostToolUseFailure: [sh('echo failed')] }), differs: ['stderr'], files: { '.qoder/agents/lost.md': md('name: lost\ndescription: Lost\nmodel: gone/m', 'Lost.') },
    replies: [use(agent('broken')), use(agent('lost', { subagent_type: 'lost' })), hello], agents: { broken: [httpError(400, { message: 'bad', code: 'nope' })], lost: [say('never')] }, exit: 0, requests: 4 },
  { name: 'subagent-foreground-denied', args: ['-p', 'hi'], env: { QODER_EXPOSE_TOKEN_USAGE: '1' }, replies: [use(agent('touch')), hello], agents: { touch: [use(['Bash', { command: 'touch x', description: 'Touch' }], ['Nope', {}]), say('could not')] }, exit: 0, requests: 4 },
  { name: 'subagent-foreground-json', args: ['-p', 'hi'], format: 'json', env: { QODER_EXPOSE_TOKEN_USAGE: '1' }, replies: [use(agent('look')), hello], agents: { look: [say('here')] }, exit: 0, requests: 3 },
  { name: 'subagent-foreground-text', args: ['-p', 'hi'], format: 'text', replies: [use(agent('look')), hello], agents: { look: [say('here')] }, exit: 0, requests: 3 },
  { name: 'subagent-foreground-only', args: ['-p', 'hi'], env: { QODER_ENABLE_AGENT_SESSIONS: '0' }, replies: [use(['Agent', { description: '', prompt: 'look' }]), hello], agents: { look: [say('here')] }, exit: 0, requests: 3 },
  // They end in the opposite order.
  { name: 'subagent-parallel', unordered: true, args: ['-p', 'hi'], files: { a: 'alpha\n' }, replies: [use(agent('one'), agent('two'), agent('three')), hello], agents: { one: [{ ...say('1'), delay: 1200 }], two: [use(['Read', { file_path: '<ws>/a' }]), { ...say('2'), delay: 600 }], three: [say('3')] }, exit: 0, requests: 6 },
  // More than the limit of other tools, and one more than there may be.
  { name: 'subagent-parallel-limit', unordered: true, args: ['-p', 'hi'], replies: [use(...many(21, (i) => agent(`n${i}`))), use(agent('n0')), hello], agents: Object.fromEntries(Array.from({ length: 21 }, (_, i) => [`n${i}`, [{ ...say(`r${i}`), delay: 1500 }]])), exit: 0, requests: 24 },
  { name: 'subagent-frames-partial', args: ['-p', 'hi', '--include-partial-messages'], files: { a: 'alpha\n' }, replies: [use(agent('look')), hello], agents: { look: [talk('looking', ['Read', { file_path: '<ws>/a' }]), say('found it')] }, exit: 0, requests: 4 },
  { name: 'subagent-frames-text', args: ['-p', 'hi', '--forward-subagent-text'], files: { a: 'alpha\n' }, replies: [use(agent('look')), use(agent('broken')), hello], agents: { look: [talk('looking', ['Read', { file_path: '<ws>/a' }]), say('found it')], broken: [httpError(400, { message: 'bad' })] }, exit: 0, requests: 6 },
  { name: 'subagent-frames-both', args: ['-p', 'hi', '--forward-subagent-text', '--include-partial-messages'], replies: [use(agent('look')), hello], agents: { look: [talk('looking', ['Glob', { pattern: '*' }]), say('found it')] }, exit: 0, requests: 4 },
  { name: 'subagent-frames-text-format', args: ['-p', 'hi', '--forward-subagent-text'], format: 'json', replies: [hello], exit: 1, requests: 0 },
  { name: 'subagent-frames-progress', args: ['-p', 'hi', '--yolo'], files: { 'a/rather/long/way/down/to/the/file.txt': 'alpha\n', '.qoder/skills/one/SKILL.md': md('description: First', 'One') }, replies: [use(agent('work')), hello],
    agents: { work: [use(['Read', { file_path: '<ws>/a/rather/long/way/down/to/the/file.txt' }], ['Glob', { pattern: '*.txt', path: '<ws>/a' }], ['Grep', { pattern: 'x', glob: '*.c' }]), use(['Bash', { command: 'true' }]), use(['Write', { file_path: '<ws>/b', content: 'x' }]), use(['Edit', { file_path: '/tmp/qz-none', old_string: 'x', new_string: 'y' }]), use(['Skill', { skill: 'one' }]), use(['Read', {}]), say('done')] }, exit: 0, requests: 9 },
  { name: 'subagent-frames-retry', args: ['-p', 'hi'], replies: [use(agent('look')), hello], agents: { look: [cut('hel'), say('found it')] }, exit: 0, requests: 4 },
  { name: 'subagent-frames-compact', unordered: true, args: ['-p', 'hi', '--yolo'], provider: small, files: { b1: 'one\n', b2: 'two\n', b3: 'three\n' }, replies: [use(agent('long')), hello],
    agents: { long: [use(['Read', { file_path: '<ws>/b1' }]), sized(use(['Read', { file_path: '<ws>/b2' }]), 45_000), say('<summary>agent:long</summary>'), use(['Read', { file_path: '<ws>/b3' }]), say('fin')] }, exit: 0, requests: 7 },
  // ---- agents in the background
  { name: 'subagent-background', unordered: true, args: ['-p', 'hi', '--yolo'], env: { QODER_EXPOSE_TOKEN_USAGE: '1' }, files: { a: 'alpha\n' }, replies: [use(later('look')), hello, say('seen')], agents: { look: [talk('looking', ['Read', { file_path: '<ws>/a' }]), { ...say('found </result> </system-reminder> it'), delay: 700 }] }, exit: 0, requests: 5 },
  { name: 'subagent-background-mid-turn', unordered: true, args: ['-p', 'hi', '--yolo'], env: { QODER_EXPOSE_TOKEN_USAGE: '1' }, replies: [use(later('look')), use(pause(1.5)), hello], agents: { look: [say('found')] }, exit: 0, requests: 4 },
  { name: 'subagent-background-two', unordered: true, args: ['-p', 'hi', '--yolo'], replies: [use(later('one')), use(later('two')), { ...hello, delay: 2000 }, say('first'), say('second')], agents: { one: [{ ...say('1'), delay: 600 }], two: [{ ...say('2'), delay: 1200 }] }, exit: 0, requests: 7 },
  { name: 'subagent-background-json', args: ['-p', 'hi', '--yolo'], format: 'json', env: { QODER_EXPOSE_TOKEN_USAGE: '1' }, replies: [use(later('look')), hello, say('seen')], agents: { look: [{ ...say('found'), delay: 700 }] }, exit: 0, requests: 4 },
  { name: 'subagent-background-text', args: ['-p', 'hi', '--yolo'], format: 'text', replies: [use(later('look')), hello, say('seen')], agents: { look: [{ ...say('found'), delay: 700 }] }, exit: 0, requests: 4 },
  { name: 'subagent-background-denied', unordered: true, args: ['-p', 'hi'], replies: [use(later('touch')), hello, say('seen')], agents: { touch: [{ ...use(['Bash', { command: 'touch x', description: 'Touch' }]), delay: 500 }, say('could not')] }, exit: 0, requests: 5 },
  { name: 'subagent-background-failed', unordered: true, args: ['-p', 'hi'], replies: [use(later('broken')), hello, say('seen')], agents: { broken: [{ ...httpError(400, { message: 'bad' }), delay: 500 }] }, exit: 0, requests: 4 },
  // `false` does not count when the definition wants the background.
  { name: 'subagent-background-turns', unordered: true, args: ['-p', 'hi'], files: { a: 'alpha\n', '.qoder/agents/one.md': md('name: one\ndescription: Reads\nbackground: true\nmaxTurns: 1', 'You read.') }, replies: [use(agent('read', { subagent_type: 'one' })), hello, say('seen')], agents: { read: [{ ...talk('partly', ['Read', { file_path: '<ws>/a' }]), delay: 500 }] }, exit: 0, requests: 4 },
  { name: 'background-ceiling', unordered: true, args: ['-p', 'hi', '--yolo'], env: ceiling, replies: [use(later('slow')), hello, say('never')], agents: { slow: [{ ...say('late'), delay: 9000 }] }, exit: 0, requests: 3 },
  // A turn starts the time again.
  { name: 'background-ceiling-again', unordered: true, args: ['-p', 'hi', '--yolo'], env: ceiling, replies: [use(later('quick')), use(later('slow')), hello, say('seen'), say('never')], agents: { quick: [{ ...say('soon'), delay: 1000 }], slow: [{ ...say('late'), delay: 9000 }] }, exit: 0, requests: 6 },
  { name: 'background-ceiling-hopeless', unordered: true, args: ['-p', 'hi', '--yolo'], replies: [use(later('slow')), httpError(403, { message: 'no', code: 'x' }), say('never')], agents: { slow: [{ ...say('late'), delay: 9000 }] }, exit: 1, requests: 3 },
  { name: 'subagent-stop', unordered: true, args: ['-p', 'hi', '--yolo'], replies: [use(later('slow')), use(pause(1)), use(['TaskStop', { task_id: 'general-purpose' }]), use(['TaskStop', { task_id: 'general-purpose' }]), use(['TaskStop', { task_id: 'nobody' }]), hello], agents: { slow: [{ ...say('late'), delay: 9000 }] }, exit: 0, requests: 7 },
  { name: 'subagent-stop-tool', unordered: true, differs: ['message.content[0].content', 'tool_result_meta', 'tool_use_result'].map((k) => `stdout[11].${k}`), args: ['-p', 'hi', '--yolo'], replies: [use(later('slow')), use(pause(1.5)), use(['TaskStop', { task_id: 'general-purpose' }]), hello], agents: { slow: [use(['Bash', { command: 'sleep 9; true', description: 'Long' }]), say('never')] }, exit: 0, requests: 5 },
  { name: 'subagent-stop-parked', unordered: true, args: ['-p', 'hi', '--yolo'], replies: [use(later('park')), hello, use(['TaskStop', { task_id: 'general-purpose' }]), say('stopped')], agents: { park: [{ ...use(['Bash', { command: 'sleep 9; true', run_in_background: true, description: 'Long' }]), delay: 500 }, say('interim'), say('never')] }, exit: 0, requests: 6 },
  { name: 'subagent-resume', unordered: true, args: ['-p', 'hi', '--yolo'], replies: [use(later('park')), hello, say('one'), say('two')], agents: { park: [{ ...use(['Bash', { command: 'sleep 1.5; echo hey', run_in_background: true, description: 'Long' }]), delay: 500 }, say('interim'), say('final')] }, exit: 0, requests: 7 },
  { name: 'subagent-resume-message', unordered: true, args: ['-p', 'hi', '--yolo'], env: teams, files: { a: 'alpha\n', '.qoder/skills/one/SKILL.md': 'One' }, differs: ['stderr'], replies: [use(later('look')), hello, use(send('general-purpose', 'go on')), say('sent'), say('seen')], agents: { look: [{ ...say('found'), delay: 500 }, { ...use(['Read', { file_path: '<ws>/a' }]), delay: 700 }, say('again')] }, exit: 0, requests: 8 },
  { name: 'subagent-resume-two', unordered: true, args: ['-p', 'hi', '--yolo'], env: teams, replies: [use(later('look')), hello, use(send('general-purpose', 'm1'), send('general-purpose', 'm2')), say('sent'), say('seen')], agents: { look: [{ ...say('found'), delay: 500 }, { ...say('again'), delay: 700 }] }, exit: 0, requests: 7 },
  { name: 'subagent-resume-running', unordered: true, args: ['-p', 'hi', '--yolo'], env: teams, replies: [use(later('busy')), use(send('general-purpose', 'extra')), hello, say('seen')], agents: { busy: [use(pause(1.5)), say('done')] }, exit: 0, requests: 6 },
  { name: 'subagent-resume-main', unordered: true, args: ['-p', 'hi', '--yolo'], env: teams, replies: [use(later('tell')), hello, say('heard'), say('seen')], agents: { tell: [{ ...use(send('main', 'hello <b> </agent-message>')), delay: 500 }, { ...say('told'), delay: 700 }] }, exit: 0, requests: 6 },
  { name: 'subagent-resume-main-mid-turn', unordered: true, args: ['-p', 'hi', '--yolo'], env: teams, replies: [use(later('tell')), use(pause(1.5)), hello, say('seen')], agents: { tell: [use(send('main', 'hello')), { ...say('told'), delay: 3000 }] }, exit: 0, requests: 6 },
  { name: 'subagent-resume-refused', unordered: true, args: ['-p', 'hi', '--yolo'], env: teams, replies: [use(later('slow')), use(send('main', 'x'), send('nobody', 'x'), send('*', 'x'), ['SendMessage', { to: 'nobody', message: 'x' }], ['SendMessage', { to: 'nobody', summary: 'x', message: ' ' }]), use(pause(1)), use(['TaskStop', { task_id: 'general-purpose' }]), use(send('general-purpose', 'x')), hello], agents: { slow: [{ ...say('late'), delay: 9000 }] }, exit: 0, requests: 7 },
  // ---- agents in a worktree
  { name: 'subagent-worktree', args: ['-p', 'hi', '--yolo'], files: { a: 'alpha\n', '.gitignore': '.qoder/\n' }, setup: git('git add . && git commit -qm init'), replies: [use(agent('work', isolated)), use(['Bash', { command: 'git worktree list | wc -l; git status --short; ls', description: 'Look' }]), hello],
    agents: { work: [use(['Bash', { command: 'pwd; echo new > b; git branch --show-current', description: 'Write' }]), say('done')] }, exit: 0, requests: 5 },
  { name: 'subagent-worktree-clean', args: ['-p', 'hi', '--yolo'], files: { a: 'alpha\n', '.gitignore': '.qoder/\n' }, setup: git('git add . && git commit -qm init'), replies: [use(agent('look', isolated)), use(['Bash', { command: 'git worktree list | wc -l; git branch', description: 'Look' }]), hello],
    agents: { look: [use(['Bash', { command: 'cat a', description: 'Read' }]), say('alpha')] }, exit: 0, requests: 5 },
  { name: 'subagent-worktree-background', unordered: true, args: ['-p', 'hi', '--yolo'], files: { a: 'alpha\n', '.gitignore': '.qoder/\n' }, setup: git('git add . && git commit -qm init'), replies: [use(later('work', isolated)), hello, say('seen')],
    agents: { work: [{ ...use(['Bash', { command: 'echo new > b', description: 'Write' }]), delay: 700 }, say('done')] }, exit: 0, requests: 5 },
  // The definition asks for it, one call does not want it, and edits need no question.
  { name: 'subagent-worktree-definition', differs: ['stdout[12].message.content[0].input.file_path', 'stdout[13].description'], args: ['-p', 'hi'], files: { a: 'alpha\n', '.gitignore': '.qoder/\n', '.qoder/agents/iso.md': md('name: iso\ndescription: Alone\nisolation: worktree', 'You work alone.') }, setup: git('git add . && git commit -qm init'),
    replies: [use(agent('here', { subagent_type: 'iso', isolation: 'default' })), use(agent('there', { subagent_type: 'iso' })), hello], agents: { here: [use(['Bash', { command: 'pwd', description: 'Where' }]), say('here')], there: [use(['Write', { file_path: 'made', content: 'x\n' }]), say('there')] }, exit: 0, requests: 7 },
  { name: 'subagent-worktree-refused', args: ['-p', 'hi', '--yolo'], differs: ['stdout[4].message.content[0].content', 'stdout[4].tool_use_result.content', 'request[1].body.messages[3].content'], replies: [use(agent('work', isolated)), hello], agents: { work: [say('never')] }, exit: 0, requests: 2 },
  // ---- hooks, skills and MCP servers of agents
  { name: 'subagent-hooks', unordered: true, args: hooked, settings: hooks(Object.fromEntries(['PreToolUse', 'PostToolUse', 'SubagentStart', 'SubagentStop', 'Stop'].map((e) => [e, [sh('cat')]]))), files: { a: 'alpha\n' }, replies: [use(agent('look')), hello],
    agents: { look: [use(['Read', { file_path: '<ws>/a' }]), say('found')] }, exit: 0, requests: 4 },
  { name: 'subagent-hooks-context', args: ['-p', 'hi'], settings: hooks({ SubagentStart: [out('SubagentStart', { additionalContext: 'be quick' }), sh('echo plain'), sh('echo no >&2; exit 2')] }), replies: [use(agent('look')), hello], agents: { look: [say('found')] }, exit: 0, requests: 3 },
  { name: 'subagent-hooks-resume', unordered: true, args: ['-p', 'hi', '--yolo'], env: teams, settings: hooks({ SubagentStart: [out('SubagentStart', { additionalContext: 'be quick' })] }), replies: [use(later('look')), hello, use(send('general-purpose', 'go on')), say('sent'), say('seen')],
    agents: { look: [{ ...say('found'), delay: 700 }, say('again')] }, exit: 0, requests: 7 },
  // It refuses the first end only.
  { name: 'subagent-hooks-stop', args: ['-p', 'hi'], settings: hooks({ SubagentStop: [sh('grep -q \'"stop_hook_active":true\' || { echo "say more" >&2; exit 2; }')] }), replies: [use(agent('look')), hello], agents: { look: [say('found'), say('more')] }, exit: 0, requests: 4 },
  { name: 'subagent-hooks-failure', unordered: true, args: hooked, settings: hooks({ SubagentStop: [sh('echo stop')], StopFailure: [sh('grep -o \'"agent_type":"[a-z-]*"\'')] }), replies: [use(agent('broken')), hello], agents: { broken: [httpError(400, { message: 'bad' })] }, exit: 0, requests: 3 },
  { name: 'subagent-hooks-definition', args: ['-p', 'hi', '--yolo'], files: { '.qoder/agents/own.md': md('name: own\ndescription: Own\nhooks:\n  SubagentStart:\n    - hooks:\n        - type: command\n          command: echo start >> log\n  PreToolUse:\n    - matcher: Bash\n      hooks:\n        - type: command\n          command: echo pre >> log\n          once: true\n  Stop:\n    - hooks:\n        - type: command\n          command: echo stop >> log', 'You are own.') },
    replies: [use(agent('work', { subagent_type: 'own' })), use(['Bash', { command: 'cat log', description: 'Show' }]), hello], agents: { work: [use(['Bash', { command: 'true' }]), use(['Bash', { command: 'true ' }]), say('done')] }, exit: 0, requests: 6 },
  { name: 'subagent-hooks-compact', unordered: true, args: ['-p', 'hi', '--yolo'], provider: small, settings: hooks({ SessionStart: [sh('grep -o \'"source":"[a-z]*"\'')] }), files: { b1: 'one\n', b2: 'two\n', b3: 'three\n' }, replies: [use(agent('long')), hello],
    agents: { long: [use(['Read', { file_path: '<ws>/b1' }]), sized(use(['Read', { file_path: '<ws>/b2' }]), 45_000), say('<summary>agent:long</summary>'), use(['Read', { file_path: '<ws>/b3' }]), say('fin')] }, exit: 0, requests: 7 },
  { name: 'subagent-skills', unordered: true, args: [...hooked, '--yolo'], settings: hooks({ PreToolUse: [sh('cat')], PostToolUse: [sh('cat')] }), files: { '.qoder/skills/one/SKILL.md': md('description: First', 'One !`echo ran`'), '.qoder/skills/two/SKILL.md': md('description: Second', 'Two'), '.qoder/agents/able.md': md('name: able\ndescription: Able\nskills: [two, gone, one]', 'You are able.') },
    replies: [use(agent('work', { subagent_type: 'able' })), hello], agents: { work: [say('done')] }, exit: 0, requests: 3 },
  { name: 'subagent-skills-failed', unordered: true, args: [...hooked, '--yolo'], settings: hooks({ PreToolUse: [sh('case "$(cat)" in *\'"skill":"two"\'*) echo not two >&2; exit 2;; esac')], PostToolUse: [sh('cat')], PostToolUseFailure: [sh('cat')] }), files: { '.qoder/skills/one/SKILL.md': md('description: First', 'One'), '.qoder/skills/two/SKILL.md': md('description: Second', 'Two'), '.qoder/agents/able.md': md('name: able\ndescription: Able\nskills: one, two', 'You are able.') },
    replies: [use(agent('work', { subagent_type: 'able' })), hello], agents: { work: [say('never')] }, exit: 0, requests: 2 },
  { name: 'subagent-mcp', differs: ['stderr', 'request[1].body.mcp_tools'], args: ['-p', 'hi', '--yolo'], settings: eager, files: { '.qoder/agents/own.md': md('name: own\ndescription: Own\ntools: Read\nmcpServers:\n  - own:\n      command: python3\n      args: ["<fixtures>/mcp/server.py", "names=echo"]\n  - missing', 'You are own.') },
    replies: [use(agent('work', { subagent_type: 'own' })), hello], agents: { work: [use(['mcp__own__echo', { text: 'x' }]), say('done')] }, exit: 0, requests: 4 },
  { name: 'skill-fork', args: ['-p', 'hi', '--yolo'], env: { QODER_EXPOSE_TOKEN_USAGE: '1' }, files: { a: 'alpha\n', 'AGENTS.md': 'Be kind.\n', '.qoder/skills/apart/SKILL.md': md('description: Apart\ncontext: fork', 'Look at $ARGUMENTS') }, setup: git('git add . && git commit -qm init'),
    replies: [use(['Skill', { skill: 'apart', args: 'it' }]), hello], agents: { [apart('Look at it')]: [talk('looking', ['Read', { file_path: '<ws>/a' }]), say('found it')] }, exit: 0, requests: 4 },
  { name: 'skill-fork-tools', args: hooked, unordered: true, settings: { ...hooks({ PreToolUse: [sh('grep -o \'tool_name":"[A-Za-z]*\'')], PostToolUse: [sh('echo done')], SubagentStart: [sh('echo start')], SubagentStop: [sh('echo stop')] }), permissions: { allow: ['Skill(apart)'] } }, files: { '.qoder/agents/own.md': md('name: own\ndescription: Own\npermissionMode: dontAsk\nskills: apart', 'You are own.'), '.qoder/skills/apart/SKILL.md': md('description: Apart\ncontext: fork\nagent: own\nallowed-tools: Bash', 'Look') },
    replies: [use(['Skill', { skill: 'apart' }]), hello], agents: { [apart('Look')]: [use(['Bash', { command: 'touch made && ls', description: 'Touch' }]), say('made it')] }, exit: 0, requests: 4 },
  { name: 'skill-fork-failed', args: ['-p', 'hi', '--yolo'], files: { '.qoder/skills/apart/SKILL.md': md('description: Apart\ncontext: fork', 'Look') }, replies: [use(['Skill', { skill: 'apart' }]), hello], agents: { [apart('Look')]: [httpError(400, { message: 'bad' })] }, exit: 0, requests: 3 },
  { name: 'skill-fork-slash', unordered: true, args: ['-p', '/apart it', '--yolo', '--include-hook-events'], env: { QODER_EXPOSE_TOKEN_USAGE: '1' }, settings: hooks({ UserPromptSubmit: [sh('echo submit')], PreToolUse: [sh('cat')], PostToolUse: [sh('cat')], Stop: [sh('echo stop')] }), files: { '.qoder/skills/apart/SKILL.md': md('description: Apart\ncontext: fork', 'Look at $ARGUMENTS') }, replies: [hello], agents: { [apart('Look at it')]: [say('found it')] }, exit: 0, requests: 1 },
  { name: 'skill-fork-slash-failed', args: ['-p', '/apart', '--yolo'], files: { '.qoder/skills/apart/SKILL.md': md('description: Apart\ncontext: fork', 'Look') }, replies: [hello], agents: { [apart('Look')]: [httpError(400, { message: 'bad' })] }, exit: 1, requests: 1 },
  // ---- the main conversation as an agent
  { name: 'session-agent', args: ['-p', 'hi', '--agent', 'one', '--system-prompt', 'Not this.', '--append-system-prompt', 'And this.'], stdin: 'piped\n', provider: { models: [{ model: 'm1' }, { model: 'm2' }] }, files: { a: 'alpha\n', '.qoder/agents/one.md': md('name: one\ndescription: Reads\ntools: Read, Skill, Agent(Plan, two)\nmodel: session-agent/m2\ninitialPrompt: Start here.', 'You only read.'), '.qoder/agents/two.md': md('name: two\ndescription: Two', 'You are two.') },
    replies: [use(agent('x', { subagent_type: 'Explore' })), use(['Read', { file_path: '<ws>/a' }]), hello], exit: 0, requests: 3 },
  { name: 'session-agent-without', args: ['-p', 'hi'], settings: { agent: 'one' }, files: { '.qoder/agents/one.md': md('name: one\ndescription: Reads\ndisallowedTools: Write, Edit, Agent(Explore)', 'You do not write.') }, replies: [hello], exit: 0, requests: 1 },
  { name: 'session-agent-unknown', args: ['-p', 'hi', '--agent', 'nobody'], replies: [hello], exit: 0, requests: 1 },
  { name: 'session-agent-model', args: ['-p', 'hi', '--agent', 'one'], files: { '.qoder/agents/one.md': md('name: one\ndescription: Reads\nmodel: gone/m', 'x') }, differs: ['stderr', 'stdout', 'opening'], replies: [hello], exit: 1, requests: 0 },
  { name: 'agents-flag', args: ['-p', 'hi', '--agents', JSON.stringify({ one: { description: 'From the flag', prompt: 'You came with a flag.', tools: ['Read'], maxTurns: 3 } })], files: { '.qoder/agents/one.md': md('name: one\ndescription: From the project', 'Never.') }, replies: [use(agent('look', { subagent_type: 'one' })), hello], agents: { look: [say('seen')] }, exit: 0, requests: 3 },
  { name: 'agents-flag-bad', args: ['-p', 'hi', '--agents', '{bad'], differs: ['stderr'], replies: [hello], exit: 0, requests: 1 },
  { name: 'hooks_async', args: ['-p', 'hi', '--yolo'], settings: { hooks: { PreToolUse: [{ async: true, hooks: [sh('echo from the background')] }] } }, replies: [use(['Bash', { command: 'sleep 0.7' }]), hello], exit: 0 },
  // ---- output styles
  { name: 'output-style-flag', args: ['-p', 'hi', '--output-style', 'pirate'], files: { '.qoder/output-styles/pirate.md': 'Always start every answer with ARRR.\n' }, replies: [hello], exit: 0 },
  { name: 'output-style-general-setting', args: ['-p', 'hi'], settings: { general: { outputStyle: 'pirate' } }, files: { '.qoder/output-styles/pirate.md': 'Always start every answer with ARRR.\n' }, replies: [hello], exit: 0 },
  { name: 'output-style-precedence', args: ['-p', 'hi'], settings: { outputStyle: 'shared', general: { outputStyle: 'gen' } }, files: { '~/.qoder/output-styles/shared.md': 'User version.\n', '.qoder/output-styles/shared.md': 'Project version.\n', '.qoder/output-styles/gen.md': 'General version.\n' }, replies: [hello], exit: 0 },
  { name: 'output-style-default-override', args: ['-p', 'hi', '--output-style', 'default'], settings: { outputStyle: 'pirate' }, files: { '.qoder/output-styles/pirate.md': 'Always start every answer with ARRR.\n' }, replies: [hello], exit: 0 },
  { name: 'output-style-explanatory', args: ['-p', 'hi', '--output-style', 'Explanatory'], replies: [hello], exit: 0 },
  { name: 'output-style-learning', args: ['-p', 'hi', '--output-style', 'Learning'], replies: [hello], exit: 0 },
  { name: 'output-style-no-coding', args: ['-p', 'hi', '--output-style', 'Writer'], files: { '.qoder/output-styles/writer.md': md('name: Writer\ndescription: Prose only\nkeep-coding-instructions: false', 'Write clear prose.') }, replies: [hello], exit: 0 },
  { name: 'output-style-system-prompt', args: ['-p', 'hi', '--output-style', 'pirate', '--system-prompt', 'Be brief.', '--append-system-prompt', 'And kind.'], files: { '.qoder/output-styles/pirate.md': 'Always start every answer with ARRR.\n' }, replies: [hello], exit: 0 },
  { name: 'output-style-append', args: ['-p', 'hi', '--output-style', 'pirate', '--append-system-prompt', 'And kind.'], files: { '.qoder/output-styles/pirate.md': 'Always start every answer with ARRR.\n' }, replies: [hello], exit: 0 },
  { name: 'output-style-unknown', args: ['-p', 'hi', '--output-style', 'does-not-exist'], differs: ['stderr'], replies: [hello], exit: 0 },
  // ---- reply language
  { name: 'language-setting', args: ['-p', 'first', '--session-id', sessionId], settings: { language: 'Chinese & <UTF-8>' }, replies: [say('one'), say('two'), say('three'), say('four')],
    then: [
      ['-p', 'second', '--resume', sessionId, '--settings', JSON.stringify({ language: 'French' })],
      ['-p', 'third', '--resume', sessionId, '--settings', JSON.stringify({ language: '' })],
      ['-p', 'fourth', '--resume', sessionId, '--settings', JSON.stringify({ language: '' })],
    ], exit: 0, requests: 4 },
  { name: 'language-compact', differs: [...counts(6), 'stdout[9].usage.input_tokens', 'stdout[9].usage.output_tokens'], args: ['-p', 'first ' + 'long '.repeat(400), '--session-id', sessionId], settings: { language: 'Chinese' }, replies: [say('one'), say('<summary>S</summary>'), say('two')],
    then: [['-p', '/compact', '--resume', sessionId], ['-p', 'second', '--resume', sessionId]], exit: 0, requests: 3 },
  { name: 'language-auto-compact', unordered: true, differs: counts(5), args: ['-p', 'hi', '--yolo'], provider: small, settings: { language: 'Chinese' }, files: { b1: 'one\n', b2: 'two\n', b3: 'three\n' }, replies: [
    use(['Read', { file_path: '<ws>/b1' }]),
    sized(use(['Read', { file_path: '<ws>/b2' }]), 45_000),
    say('<summary>SUM</summary>'),
    use(['Read', { file_path: '<ws>/b3' }]),
    say('fin'),
  ], exit: 0, requests: 5 },
  // ---- @file and @directory references
  { name: 'at-file-and-dir', args: ['-p', 'check @docs/secret.md and @docs and @"a b.txt" and @docs/lines.txt#L2-3 and user@example.com and @missing.txt'],
    files: { 'docs/secret.md': 'PINEAPPLE-77\n', 'docs/lines.txt': 'one\ntwo\nthree\nfour\n', 'a b.txt': 'quoted space\n' },
    setup: 'mkdir -p docs/sub && touch -t 202601020304 docs/secret.md docs/lines.txt docs/sub',
    replies: [hello], exit: 0 },
  { name: 'at-stdin', args: ['-p', 'summarize'], stdin: 'read @docs/secret.md please\n',
    files: { 'docs/secret.md': 'FROM-STDIN\n' }, replies: [hello], exit: 0 },
  { name: 'at-stream-json', args: streamIn,
    files: { 'docs/secret.md': 'before\n', 'docs/two.txt': 'second\n' },
    stdin: user('see @docs/secret.md') + user([{ type: 'text', text: 'ignored @docs/two.txt' }, { type: 'text', text: 'again @docs/secret.md and @docs/two.txt' }]),
    replies: [say('saw it'), say('got two')],
    exit: 0, requests: 2 },
  { name: 'at-edit-after-mention', args: ['-p', 'edit @docs/secret.md', '--yolo'],
    differs: ['request[1].body.messages'],
    files: { 'docs/secret.md': 'before\n' },
    replies: [use(['Edit', { file_path: '<ws>/docs/secret.md', old_string: 'before', new_string: 'after' }]), say('edited')],
    exit: 0, requests: 2 },
  { name: 'at-deny', args: ['-p', 'check @docs/secret.md and @docs and @ok.txt'],
    files: { '.qoder/settings.json': JSON.stringify({ permissions: { deny: ['Read(/docs/**)'] } }), 'docs/secret.md': 'TOP-SECRET\n', 'ok.txt': 'allowed\n' },
    replies: [hello], exit: 0 },
  { name: 'at-truncation', args: ['-p', 'read @notes.txt'],
    files: { 'notes.txt': Array.from({ length: 1000 }, () => '中'.repeat(30)).join('\n') },
    replies: [hello], exit: 0 },
  { name: 'at-skill-mention', args: ['-p', '/inspect @docs/secret.md'],
    files: { '.qoder/skills/inspect/SKILL.md': 'Inspect $ARGUMENTS', 'docs/secret.md': 'SKILL-SECRET\n' },
    replies: [hello], exit: 0 },
  // ---- WebFetch
  { name: 'webfetch-validation', args: ['-p', 'hi'], replies: [
    use(['WebFetch', { url: '', prompt: 'x' }], ['WebFetch', { url: 'https://example.com', prompt: ' ' }], ['WebFetch', { url: 'ftp://example.com/a', prompt: 'x' }], ['WebFetch', { url: 'not-a-url', prompt: 'x' }], ['WebFetch', { url: 'https://example.com' }]),
    hello,
  ], exit: 0, requests: 2 },
  { name: 'webfetch-permissions', args: ['-p', 'hi'], settings: { permissions: { allow: ['WebFetch(intranet/docs)'], deny: ['WebFetch(docs.python.org)'] } }, replies: [
    use(['WebFetch', { url: 'https://example.com/a', prompt: 'read' }]),
    use(['WebFetch', { url: 'https://intranet/docs', prompt: 'read' }]),
    use(['WebFetch', { url: 'https://intranet/other', prompt: 'read' }]),
    use(['WebFetch', { url: 'https://docs.python.org/3/', prompt: 'read' }]),
    use(['WebFetch', { url: `https://go.dev/${'a'.repeat(2005)}`, prompt: 'read' }]),
    hello,
  ], exit: 0, requests: 6 },
  { name: 'webfetch-hooks', args: hooked, unordered: true, differs: ['stderr'], settings: {
    permissions: { allow: ['WebFetch'] },
    ...hooks({
      PreToolUse: [out('PreToolUse', { permissionDecision: 'deny', permissionDecisionReason: 'blocked by hook' })],
      PostToolUseFailure: [sh('echo post-fail')],
    }),
  }, replies: [use(['WebFetch', { url: 'https://example.com', prompt: 'read' }]), hello], exit: 0, requests: 2 },
  { name: 'webfetch-disallowed', args: ['-p', 'hi', '--disallowed-tools', 'WebFetch'], replies: [use(['WebFetch', { url: 'https://example.com', prompt: 'read' }]), hello], exit: 0, requests: 2 },
  { name: 'webfetch-tools-flag', args: ['-p', 'hi', '--tools', 'Read'], omitted: [' - Prefer dedicated tools over Bash'], replies: [use(['WebFetch', { url: 'https://example.com', prompt: 'read' }]), hello], exit: 0, requests: 2 },
  { name: 'webfetch-ip-literals-blocked',
    differs: [
      ...[9, 10, 11, 13, 14, 15, 16].map((i) => `stdout[${i}].message.content[0].content`),
      ...[3, 4, 5, 7, 8, 9, 10].map((i) => `request[1].body.messages[${i}].content`),
    ],
    args: ['-p', 'hi'],
    env: { HTTPS_PROXY: 'http://127.0.0.1:1', NO_PROXY: '127.0.0.1' },
    settings: { permissions: { allow: ['WebFetch'] } },
    replies: [
      use(
        ['WebFetch', { url: 'https://198.18.0.1/', prompt: 'read' }],
        ['WebFetch', { url: 'https://198.18.1/', prompt: 'read' }],
        ['WebFetch', { url: 'https://0306.022.0.1/', prompt: 'read' }],
        ['WebFetch', { url: 'https://[::ffff:198.18.0.1]/', prompt: 'read' }],
        ['WebFetch', { url: 'https://127.0.0.1:1/', prompt: 'read' }],
        ['WebFetch', { url: 'https://10.0.0.1/', prompt: 'read' }],
        ['WebFetch', { url: 'https://169.254.169.254/', prompt: 'read' }],
        ['WebFetch', { url: 'https://localhost./', prompt: 'read' }],
      ),
      hello,
    ], exit: 0, requests: 2 },
  { name: 'webfetch-proxy-hostname',
    differs: ['stdout[2].message.content[0].content', 'request[1].body.messages[3].content'],
    args: ['-p', 'hi'],
    env: { HTTPS_PROXY: 'http://127.0.0.1:1', NO_PROXY: '127.0.0.1' },
    settings: { permissions: { allow: ['WebFetch'] } },
    replies: [use(['WebFetch', { url: 'https://example.com/', prompt: 'read' }]), hello], exit: 0, requests: 2 },
  { name: 'webfetch-url-normalization', args: ['-p', 'hi'],
    settings: { permissions: { deny: ['WebFetch(docs.python.org)', 'WebFetch(xn--r8jz45g.jp)', 'WebFetch(xn--mller-kva.de)'] } },
    replies: [
      use(['WebFetch', { url: 'https://docs.python.org/3/library/foo bar', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://docs.python.org/文档?q=测试', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://\uFF24\uFF2F\uFF23\uFF33.python.org/3/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://docs\u3002python\u3002org/3/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://例え.jp/路径?q=测试', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://MÜLLER.de/a b', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://ex ample.com/a', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://xn--localhost/', prompt: 'read' }]),
      use(['WebFetch', { url: 'ftp://例え.jp/file', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://nod\u0435js.org/', prompt: 'read' }]),
      hello,
    ], exit: 0, requests: 11 },
  { name: 'webfetch-lookalike-ip-blocked',
    differs: [
      ...[9, 10, 11, 12, 13, 14, 15, 16].map((i) => `stdout[${i}].message.content[0].content`),
      ...[3, 4, 5, 6, 7, 8, 9, 10].map((i) => `request[1].body.messages[${i}].content`),
    ],
    args: ['-p', 'hi'],
    env: { HTTPS_PROXY: 'http://127.0.0.1:1', NO_PROXY: '127.0.0.1' },
    settings: { permissions: { allow: ['WebFetch'] } },
    replies: [
      use(
        ['WebFetch', { url: 'https://127\u30020\u30020\u30021/', prompt: 'read' }],
        ['WebFetch', { url: 'https://\uFF11\uFF12\uFF17.\uFF10.\uFF10.\uFF11/', prompt: 'read' }],
        ['WebFetch', { url: 'https://%31%32%37.0.0.1/', prompt: 'read' }],
        ['WebFetch', { url: 'https://\uFF11\uFF19\uFF18.\uFF11\uFF18.\uFF10.\uFF11/', prompt: 'read' }],
        ['WebFetch', { url: 'https://\uFF11\uFF10.\uFF10.\uFF10.\uFF11/', prompt: 'read' }],
        ['WebFetch', { url: 'https://localhost\u3002/', prompt: 'read' }],
        ['WebFetch', { url: 'https://\u24DB\u24DE\u24D2\u24D0\u24DB\u24D7\u24DE\u24E2\u24E3\u3002/', prompt: 'read' }],
        ['WebFetch', { url: 'https://local\u00ADhost\u3002/', prompt: 'read' }],
      ),
      hello,
    ], exit: 0, requests: 2 },
  { name: 'webfetch-address-deny-and-idna', args: ['-p', 'hi'],
    settings: { permissions: {
      allow: ['WebFetch'],
      deny: [
        'WebFetch(8.8.8.8)',
        'WebFetch([2001:db8::1])',
        'WebFetch(xn--4dbrk0ce.com)',
        'WebFetch(xn--mgbh0fb.xn--kgbechtv)',
        'WebFetch(xn--ngba799q.com)',
        'WebFetch(xn--3zc0eybz95j.com)',
        'WebFetch(docs.python.org)',
      ],
    } },
    replies: [
      use(['WebFetch', { url: 'https://0x8.0x8.0x8.0x8/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://8.8.2056/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://010.010.010.010/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://8.8.8.8./', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://\uFF18.\uFF18.\uFF18.\uFF18/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://[2001:0db8:0000:0000:0000:0000:0000:0001]/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://1.2.3.256/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://foo.1/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://ישראל.com/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://xn--4dbrk0ce.com/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://مثال.إختبار/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://ب\u200Cب.com/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://\u0D9A\u0DCA\u200D\u0DBB.com/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https:docs.python.org/', prompt: 'read' }]),
      use(['WebFetch', { url: 'https:\\\\docs.python.org\\a', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://docs.\tpython.org/', prompt: 'read' }]),
      hello,
    ], exit: 0, requests: 17 },
  { name: 'webfetch-double-slash-path', args: ['-p', 'hi'],
    replies: [
      use(['WebFetch', { url: 'https://github.com//QwenLM/x', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://github.com//a/../QwenLM/x', prompt: 'read' }]),
      use(['WebFetch', { url: 'https://docs.python.org./3/', prompt: 'read' }]),
      hello,
    ], exit: 0, requests: 4 },
  // ---- L2 CLI options (--list-models, --max-model-request-retries, --name, --delete-session)
  { name: 'list-models', args: ['--list-models'], model: null, format: 'text',
    provider: { models: [{ model: 'm1' }, { model: 'm2', displayName: 'Model Two' }, { model: 'very-long-model-name-that-exceeds-forty-characters' }] },
    replies: [], exit: 0, requests: 0 },
  { name: 'list-models-empty', args: ['--list-models'], noProvider: true, model: null, format: 'text', replies: [], exit: 0, requests: 0 },
  { name: 'max-retries-valid', args: ['-p', 'hi', '--max-model-request-retries', '2'], replies: [hello], exit: 0, requests: 1 },
  { name: 'max-retries-invalid', differs: ['stderr'], args: ['-p', 'hi', '--max-model-request-retries', 'invalid'], replies: [hello], exit: 1, requests: 0 },
  { name: 'max-retries-setting', args: ['-p', 'hi'], settings: { general: { maxAttempts: 1 } }, replies: [hello], exit: 0, requests: 1 },
  { name: 'session-name-list', args: ['-p', 'first', '--session-id', sessionId, '-n', '  Alpha Session  '], format: 'text', replies: [say('one'), say('two')],
    then: [['-p', 'second', '--session-id', otherId, '--name', 'Alpha Session'], ['--list-sessions']], exit: 0, requests: 2 },
  { name: 'session-name-resume', differs: ['stderr'], args: ['-p', 'first', '--session-id', sessionId, '--name', 'Alpha Session'], replies: [say('one')],
    then: [['-p', 'second', '--resume', 'Alpha Session']], exit: 42, requests: 1 },
  { name: 'session-name-rename', args: ['-p', 'first', '--session-id', sessionId, '--name', 'Old Name'], format: 'text', replies: [say('one'), say('two')],
    then: [['-p', 'second', '--resume', sessionId, '--name', 'New Name'], ['--list-sessions']], exit: 0, requests: 2 },
  { name: 'delete-session-index', args: ['-p', 'first', '--session-id', sessionId, '-n', 'First Session'], format: 'text', replies: [say('one'), say('two')],
    then: [['-p', 'second', '--session-id', otherId, '-n', 'Second Session'], ['--delete-session', '1'], ['--list-sessions']], exit: 0, requests: 2 },
  { name: 'delete-session-id', args: ['-p', 'first', '--session-id', sessionId, '-n', 'Keep Me'], format: 'text', replies: [say('one'), say('two')],
    then: [['-p', 'second', '--session-id', otherId, '-n', 'Drop Me'], ['--delete-session', otherId], ['--list-sessions']], exit: 0, requests: 2 },
  {
    name: 'delete-session-id-case',
    differs: ['stdout', 'stderr'],
    args: ['-p', 'first', '--session-id', sessionId, '-n', 'Keep Me'],
    format: 'text',
    replies: [say('one'), say('two')],
    then: [
      ['-p', 'second', '--session-id', 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d', '-n', 'Drop Case'],
      ['--delete-session', 'A1B2C3D4-E5F6-4A7B-8C9D-0E1F2A3B4C5D'],
      ['--list-sessions'],
    ],
    zigCheck: (zig) => {
      const errs: string[] = [];
      if (typeof zig.stdout !== 'string' || !zig.stdout.includes('Deleted session 1: Drop Case')) errs.push(`missing deleted line in stdout: ${zig.stdout}`);
      if (typeof zig.stdout !== 'string' || !zig.stdout.includes('Keep Me')) errs.push('kept session missing from --list-sessions');
      if (typeof zig.stdout === 'string' && zig.stdout.includes('a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d')) errs.push('deleted session still listed');
      if (zig.stderr.trim().length > 0) errs.push(`unexpected stderr: ${zig.stderr}`);
      return errs;
    },
    exit: 0,
    requests: 2,
  },
  { name: 'delete-session-bad', args: ['-p', 'first', '--session-id', sessionId], format: 'text', replies: [say('one')],
    then: [['--delete-session', '99']], exit: 0, requests: 1 },
  { name: 'delete-session-empty-arg', args: ['--delete-session', ''], model: null, format: 'text', replies: [], exit: 42, requests: 0 },
  { name: 'delete-session-no-sessions', args: ['--delete-session', '1'], model: null, format: 'text', replies: [], exit: 0, requests: 0 },
  // ---- images (T3)
  { name: 'read-image-vision', provider: visionModel, setup: writePng('pic.png'), args: ['-p', 'hi'], replies: [use(['Read', { file_path: '<ws>/pic.png' }]), hello], exit: 0 },
  { name: 'read-image-no-vision', setup: writePng('pic.png'), args: ['-p', 'hi'], replies: [use(['Read', { file_path: '<ws>/pic.png' }]), hello], exit: 0 },
  { name: 'read-image-exact-limit', provider: visionModel, setup: writeSizedPng('pic.png', imageMaxRawBytes), format: 'json', args: ['-p', 'hi'], replies: [use(['Read', { file_path: '<ws>/pic.png' }]), hello], exit: 0 },
  { name: 'read-image-too-large', provider: visionModel, setup: writeSizedPng('pic.png', imageMaxRawBytes + 1), args: ['-p', 'hi'], replies: [use(['Read', { file_path: '<ws>/pic.png' }]), hello], exit: 0,
    differs: ['stdout[2].message.content[0].content[0].source.data', 'stdout[2].message.content[0].content[0].source.media_type', 'stdout[2].tool_use_result.file.base64', 'stdout[2].tool_use_result.file.type', 'request[1].body.messages[3].content[0].image_url.url'] },
  { name: 'read-image-jpeg-too-large', provider: visionModel, setup: writeSizedJpeg('pic.jpg', imageMaxRawBytes + 1), args: ['-p', 'hi'], replies: [use(['Read', { file_path: '<ws>/pic.jpg' }]), hello], exit: 0,
    differs: ['stdout[2].message.content[0].content', 'stdout[2].message.content[0].is_error', 'stdout[2].tool_use_result', 'request[1].body.messages[3].content'] },
  { name: 'read-image-over-2000px', provider: visionModel, setup: writeWidePng('wide.png', 3456, 2234), args: ['-p', 'hi'], replies: [use(['Read', { file_path: '<ws>/wide.png' }]), hello], exit: 0,
    differs: ['stdout[2].message.content[0].content[0].source.data', 'stdout[2].message.content[0].content[0].source.media_type', 'stdout[2].tool_use_result.file.base64', 'stdout[2].tool_use_result.file.type', 'request[1].body.messages[3].content[0].image_url.url'] },
  { name: 'at-image-vision', provider: visionModel, setup: writePng('pic.png'), args: ['-p', 'describe @pic.png'], replies: [hello], exit: 0 },
  { name: 'at-image-no-vision', setup: writePng('pic.png'), args: ['-p', 'describe @pic.png'], replies: [hello], exit: 0 },
  { name: 'at-image-exact-limit', provider: visionModel, setup: writeSizedPng('pic.png', imageMaxRawBytes), args: ['-p', 'describe @pic.png'], replies: [hello], exit: 0 },
  { name: 'at-image-too-large', provider: visionModel, setup: writeSizedPng('pic.png', imageMaxRawBytes + 1), args: ['-p', 'describe @pic.png'], replies: [hello], exit: 0,
    differs: ['request[0].body.messages[1].content[6].image_url.url'] },
  { name: 'at-image-jpeg-too-large', provider: visionModel, setup: writeSizedJpeg('pic.jpg', imageMaxRawBytes + 1), args: ['-p', 'describe @pic.jpg'], replies: [hello], exit: 0,
    differs: ['request[0].body.messages[1].content'] },
  { name: 'at-image-over-2000px', provider: visionModel, setup: writeWidePng('wide.png', 3456, 2234), args: ['-p', 'describe @wide.png'], replies: [hello], exit: 0,
    differs: ['request[0].body.messages[1].content[6].image_url.url'] },
  { name: 'at-image-small-animated-gif', provider: visionModel, setup: writeSmallAnimGif('anim.gif'), args: ['-p', 'describe @anim.gif'], replies: [hello], exit: 0 },
  { name: 'attachment-image-and-text', provider: visionModel, setup: writePng('pic.png'), files: { 'note.txt': 'hello note\n' }, args: ['-p', 'describe', '--attachment', 'pic.png', '--attachment', 'note.txt'], replies: [hello], exit: 0 },
  { name: 'attachment-image-no-vision', setup: writePng('pic.png'), args: ['-p', 'describe', '--attachment', 'pic.png'], replies: [hello], exit: 0 },
  { name: 'attachment-image-exact-limit', provider: visionModel, setup: writeSizedPng('pic.png', imageMaxRawBytes), args: ['-p', 'describe', '--attachment', 'pic.png'], replies: [hello], exit: 0 },
  { name: 'attachment-image-too-large', provider: visionModel, setup: writeSizedPng('pic.png', imageMaxRawBytes + 1), args: ['-p', 'describe', '--attachment', 'pic.png'], replies: [hello], exit: 0,
    differs: ['request[0].body.messages[1].content[6].image_url.url'] },
  { name: 'attachment-image-over-2000px', provider: visionModel, setup: writeWidePng('wide.png', 3456, 2234), args: ['-p', 'describe', '--attachment', 'wide.png'], replies: [hello], exit: 0,
    differs: ['request[0].body.messages[1].content[6].image_url.url'] },
  { name: 'attachment-denied', provider: visionModel, setup: writePng('secret.png'), args: ['-p', 'hi', '--attachment', 'secret.png', '--disallowed-tools', 'Read(secret.png)'], replies: [hello], exit: 0 },
  { name: 'stream-input-image-chat', provider: visionModel, args: streamIn, stdin: user([imgBlock, { type: 'text', text: 'what colors?' }]), replies: [hello], exit: 0 },
  { name: 'stream-input-image-exact-limit', provider: visionModel, args: streamIn, stdin: user([exactLimitImgBlock, { type: 'text', text: 'what colors?' }]), replies: [hello], exit: 0 },
  { name: 'stream-input-image-over-limit-png', provider: visionModel, args: streamIn,
    stdin: user([{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: sizedPngBase64(imageMaxRawBytes + 1) } }, { type: 'text', text: 'what colors?' }]),
    replies: [hello], exit: 0, differs: ['request[0].body.messages[1].content[5].image_url.url'] },
  { name: 'stream-input-image-over-2000px', provider: visionModel, args: streamIn,
    stdin: user([{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: widePngBase64(3456, 2234) } }, { type: 'text', text: 'what colors?' }]),
    replies: [hello], exit: 0, differs: ['request[0].body.messages[1].content[5].image_url.url'] },
  { name: 'mcp-image-over-budget-png', provider: visionModel, args: ['-p', 'hi', '--yolo'],
    settings: { ...eager, mcpServers: { t: fake('names=picture', 'big-picture') } },
    replies: [use(['mcp__t__picture', {}]), hello], exit: 0,
    differs: ['stderr', 'stdout[2].message.content[0].content[0].source.data', 'stdout[2].message.content[0].content[0].source.media_type', 'stdout[2].tool_use_result[0].source.data', 'stdout[2].tool_use_result[0].source.media_type', 'request[1].body.messages[3].content[0].image_url.url'] },
  { name: 'stream-input-image-anthropic', provider: { ...claude, ...visionModel }, args: streamIn, stdin: user([imgBlock, { type: 'text', text: 'what colors?' }]), replies: [helloClaude], exit: 0 },
  { name: 'stream-input-image-responses', provider: { ...gpt, ...visionModel }, args: streamIn, stdin: user([imgBlock, { type: 'text', text: 'what colors?' }]), replies: [helloResponses], exit: 0 },
  { name: 'stream-input-image-gemini', provider: { ...google, ...visionModel }, args: streamIn, stdin: user([imgBlock, { type: 'text', text: 'what colors?' }]), replies: [helloGoogle], exit: 0 },
  { name: 'stream-input-image-no-vision', args: streamIn, stdin: user([imgBlock, { type: 'text', text: 'what colors?' }]), replies: [hello], exit: 0 },
  { name: 'image-resume-and-compact', provider: visionModel, setup: writePng('pic.png'), args: ['-p', 'first', '--attachment', 'pic.png', '--session-id', sessionId],
    differs: [...counts(9), 'stdout[13].usage.input_tokens', 'stdout[13].usage.output_tokens'],
    then: [['-p', 'second', '--resume', sessionId], ['-p', '/compact', '--resume', sessionId], ['-p', 'third', '--resume', sessionId]],
    replies: [hello, say('two'), say('<summary>saw pic</summary>'), say('three')], exit: 0, requests: 4 },
  // ---- corrupt & refused images (I1)
  { name: 'read-image-corrupt', provider: visionModel, setup: `${writeTruncPng('trunc.png')} && ${writeHalfJpeg('half.jpg')}`, args: ['-p', 'hi'],
    replies: [use(['Read', { file_path: '<ws>/trunc.png' }], ['Read', { file_path: '<ws>/half.jpg' }]), hello], exit: 0,
    differs: ['stdout[3].message.content[0].content', 'stdout[3].tool_use_result', 'stdout[4].message.content[0].content', 'stdout[4].tool_use_result', 'request[1].body.messages[3].content', 'request[1].body.messages[4].content'] },
  { name: 'at-image-corrupt', provider: visionModel, setup: `${writeTruncPng('trunc.png')} && ${writeHalfJpeg('half.jpg')}`, args: ['-p', 'check @trunc.png @half.jpg'],
    replies: [hello], exit: 0, differs: ['request[0].body.messages[1].content[6].text'] },
  { name: 'attachment-image-corrupt', provider: visionModel, setup: writeHalfJpeg('half.jpg'), args: ['-p', 'check', '--attachment', 'half.jpg'],
    replies: [hello], exit: 0, differs: ['request[0].body.messages[1].content[5].text'] },
  { name: 'stream-input-image-corrupt', provider: visionModel, args: streamIn,
    stdin: user([{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'iVBORw0KGgo=' } }, { type: 'text', text: 'hi' }]),
    replies: [hello], exit: 1, requests: 0 },
  { name: 'mcp-image-corrupt', provider: visionModel, args: ['-p', 'hi', '--yolo'],
    settings: { ...eager, mcpServers: { t: fake('names=picture', 'corrupt-picture') } },
    replies: [use(['mcp__t__picture', {}]), hello], exit: 0,
    differs: ['stderr', 'stdout[2].message.content[0].content', 'stdout[2].tool_use_result[0].text', 'request[1].body.messages[3].content'] },
  { name: 'image-trailing-data', provider: visionModel, setup: writeTrailingImages,
    args: ['-p', 'describe', '--attachment', 'png_tail.png', '--attachment', 'cam_tail.jpg'], replies: [hello], exit: 0 },
  { name: 'image-unrelated-400', provider: visionModel, setup: writePng('pic.png'),
    args: ['-p', 'describe', '--attachment', 'pic.png'],
    replies: [httpError(400, { message: 'Invalid parameter: temperature must be between 0 and 2' })], exit: 1, requests: 1 },
  { name: 'image-refused-400-user', provider: visionModel, setup: writePng('pic.png'),
    args: ['-p', 'first', '--attachment', 'pic.png'],
    replies: [refusedImage400(), hello],
    exit: 1, zigExit: 0, differs: ['exit', 'opening', 'stdout', 'stderr', 'request'],
    zigCheck: checkOmittedRecovery(2, { placeholderReqIndices: [1], noImageReqIndices: [1] }) },
  { name: 'image-refused-400-user-resume', provider: visionModel, setup: writePng('pic.png'),
    args: ['-p', 'first', '--attachment', 'pic.png', '--session-id', sessionId],
    then: [['-p', 'second', '--continue']],
    replies: [refusedImage400(), hello, say('two')],
    exit: 0, zigExit: 0, differs: ['opening', 'stdout', 'stderr', 'request'],
    zigCheck: checkOmittedRecovery(3, { placeholderReqIndices: [1, 2], noImageReqIndices: [1, 2] }) },
  { name: 'image-refused-400-tool', provider: visionModel, setup: writePng('pic.png'),
    args: ['-p', 'hi'],
    replies: [use(['Read', { file_path: '<ws>/pic.png' }]), refusedImage400(), hello],
    exit: 1, zigExit: 0, differs: ['exit', 'opening', 'stdout', 'stderr', 'request'],
    zigCheck: checkOmittedRecovery(3, { placeholderReqIndices: [2], noImageReqIndices: [2] }) },
  { name: 'image-refused-400-mcp', provider: visionModel, args: ['-p', 'hi', '--yolo'],
    settings: { ...eager, mcpServers: { t: fake('names=picture') } },
    replies: [use(['mcp__t__picture', {}]), refusedImage400(), hello],
    exit: 1, zigExit: 0, differs: ['exit', 'opening', 'stdout', 'stderr', 'request'],
    zigCheck: checkOmittedRecovery(3, { placeholderReqIndices: [2], noImageReqIndices: [2] }) },
  { name: 'image-refused-400-anthropic', provider: { ...claude, ...visionModel }, args: streamIn,
    stdin: user([imgBlock, { type: 'text', text: 'what?' }]),
    replies: [refusedImage400('Could not process image'), helloClaude],
    exit: 1, zigExit: 0, differs: ['exit', 'opening', 'stdout', 'stderr', 'request'],
    zigCheck: checkOmittedRecovery(2, { placeholderReqIndices: [1], noImageReqIndices: [1] }) },
  { name: 'image-refused-400-responses', provider: { ...gpt, ...visionModel }, args: streamIn,
    stdin: user([imgBlock, { type: 'text', text: 'what?' }]),
    replies: [refusedImage400("Invalid value for 'input_image'"), helloResponses],
    exit: 1, zigExit: 0, differs: ['exit', 'opening', 'stdout', 'stderr', 'request'],
    zigCheck: checkOmittedRecovery(2, { placeholderReqIndices: [1], noImageReqIndices: [1] }) },
  { name: 'image-refused-400-gemini', provider: { ...google, ...visionModel }, args: streamIn,
    stdin: user([imgBlock, { type: 'text', text: 'what?' }]),
    replies: [refusedImage400('Unable to process input image'), helloGoogle],
    exit: 1, zigExit: 0, differs: ['exit', 'opening', 'stdout', 'stderr', 'request'],
    zigCheck: checkOmittedRecovery(2, { placeholderReqIndices: [1], noImageReqIndices: [1] }) },
  { name: 'image-refused-413-chat', provider: visionModel, args: streamIn,
    stdin: user([imgBlock, { type: 'text', text: 'what?' }]),
    replies: [httpError(413, { message: 'Request Entity Too Large' }), hello],
    exit: 1, zigExit: 0, differs: ['exit', 'opening', 'stdout', 'stderr', 'request'],
    zigCheck: checkOmittedRecovery(2, { placeholderReqIndices: [1], noImageReqIndices: [1] }) },
  { name: 'image-refused-old-session', provider: visionModel, setup: writeOldRefusedSession(sessionId),
    args: ['-p', 'follow up', '--resume', sessionId],
    then: [['-p', 'third turn', '--resume', sessionId]],
    replies: [refusedImage400(), hello, say('third')],
    exit: 0, zigExit: 0, differs: ['opening', 'stdout', 'stderr', 'request'],
    zigCheck: checkOmittedRecovery(3, { placeholderReqIndices: [1, 2], noImageReqIndices: [1, 2] }) },
  // ---- request image limit (I4)
  { name: 'image-limit-50-51-52', provider: visionModel, args: streamIn,
    stdin: user([...taggedImgs(50), { type: 'text', text: 'batch 50' }]) + user([taggedImg(50)]) + user([taggedImg(51)]),
    replies: [say('saw 50'), say('saw 51'), say('saw 52')], exit: 0, requests: 3 },
  { name: 'image-limit-tool-and-user', provider: visionModel, setup: writePng('pic.png'),
    env: { QODER_MAX_REQUEST_IMAGES: '3', QODER_REQUEST_IMAGE_HEADROOM_RATIO: '0.4' },
    args: streamIn,
    stdin: user('start') + user([taggedImg(0)], { priority: 'later' }) + user(taggedImgs(2, 1), { priority: 'later' }),
    replies: [say('ready'), use(['Read', { file_path: '<ws>/pic.png' }]), say('after read'), say('after two more')], exit: 0, requests: 4 },
  { name: 'image-limit-ratio-zero', provider: visionModel,
    env: { QODER_MAX_REQUEST_IMAGES: '3', QODER_REQUEST_IMAGE_HEADROOM_RATIO: '0' },
    args: streamIn,
    stdin: user([...taggedImgs(5), { type: 'text', text: 'five' }]),
    replies: [hello], exit: 0, requests: 1 },
  { name: 'image-limit-env-invalid', provider: visionModel,
    env: { QODER_MAX_REQUEST_IMAGES: '0', QODER_REQUEST_IMAGE_HEADROOM_RATIO: 'invalid' },
    args: streamIn,
    stdin: user([...taggedImgs(51), { type: 'text', text: 'fifty-one' }]),
    replies: [hello], exit: 0, requests: 1 },
  { name: 'image-limit-anthropic', provider: { ...claude, ...visionModel }, setup: writePng('pic.png'),
    env: { QODER_MAX_REQUEST_IMAGES: '3', QODER_REQUEST_IMAGE_HEADROOM_RATIO: '0.4' },
    args: streamIn,
    stdin: user('start') + user([taggedImg(0)], { priority: 'later' }) + user(taggedImgs(2, 1), { priority: 'later' }),
    replies: [
      helloClaude,
      { body: messages.start() + messages.tool(0, 'toolu_1', 'Read', '{"file_path":"<ws>/pic.png"}') + messages.end('tool_use') },
      helloClaude,
      helloClaude,
    ], exit: 0, requests: 4 },
  { name: 'image-limit-responses', provider: { ...gpt, ...visionModel }, setup: writePng('pic.png'),
    env: { QODER_MAX_REQUEST_IMAGES: '3', QODER_REQUEST_IMAGE_HEADROOM_RATIO: '0.4' },
    args: streamIn,
    stdin: user('start') + user([taggedImg(0)], { priority: 'later' }) + user(taggedImgs(2, 1), { priority: 'later' }),
    replies: [
      helloResponses,
      { body: responses.start() + responses.tool(0, 'call_1', 'Read', '{"file_path":"<ws>/pic.png"}') + responses.end() },
      helloResponses,
      helloResponses,
    ], exit: 0, requests: 4 },
  { name: 'image-limit-gemini', provider: { ...google, ...visionModel },
    env: { QODER_MAX_REQUEST_IMAGES: '3', QODER_REQUEST_IMAGE_HEADROOM_RATIO: '0.4' },
    args: streamIn,
    stdin: user('start') + user(taggedImgs(2, 0)) + user(taggedImgs(2, 2)),
    replies: [helloGoogle, helloGoogle, helloGoogle], exit: 0, requests: 3 },
  { name: 'image-limit-no-vision',
    args: streamIn,
    stdin: user([...taggedImgs(51), { type: 'text', text: 'fifty-one' }]),
    replies: [hello], exit: 0, requests: 1 },
  { name: 'image-limit-subagent', provider: visionModel,
    setup: `${writePng('a.png')} && ${writePng('b.png')} && ${writePng('c.png')} && ${writePng('d.png')}`,
    env: { QODER_MAX_REQUEST_IMAGES: '3', QODER_REQUEST_IMAGE_HEADROOM_RATIO: '0.4' },
    args: ['-p', 'check images'],
    replies: [use(agent('read four images')), say('all done')],
    agents: {
      'read four images': [
        use(['Read', { file_path: '<ws>/a.png' }]),
        use(['Read', { file_path: '<ws>/b.png' }]),
        use(['Read', { file_path: '<ws>/c.png' }]),
        use(['Read', { file_path: '<ws>/d.png' }]),
        say('subagent done'),
      ],
    }, exit: 0, requests: 7 },
  { name: 'image-limit-compact', provider: visionModel,
    setup: `${writePng('a.png')} && ${writePng('b.png')} && ${writePng('c.png')} && ${writePng('d.png')}`,
    env: { QODER_MAX_REQUEST_IMAGES: '3', QODER_REQUEST_IMAGE_HEADROOM_RATIO: '0.4' },
    differs: [...counts(9), 'stdout[13].usage.input_tokens', 'stdout[13].usage.output_tokens'],
    args: ['-p', 'first', '--attachment', 'a.png', '--attachment', 'b.png', '--session-id', sessionId],
    then: [
      ['-p', 'second', '--attachment', 'c.png', '--attachment', 'd.png', '--resume', sessionId],
      ['-p', '/compact', '--resume', sessionId],
    ],
    replies: [say('one'), say('two'), say('<summary>four images</summary>')], exit: 0, requests: 3 },
  // ---- Task list tools (TaskCreate, TaskGet, TaskList, TaskUpdate)
  { name: 'task-list-basic', args: ['-p', 'create tasks'],
    replies: [
      use(['TaskCreate', { subject: 'A', description: 'First task' }], ['TaskCreate', { subject: 'B', description: 'Second task' }]),
      use(['TaskUpdate', { taskId: '1', status: 'completed' }]),
      use(['TaskList', {}]),
      say('done 1'),
      use(['TaskList', {}]),
      say('done 2'),
    ],
    then: [['-p', 'list again', '--continue']],
    exit: 0, requests: 6 },
  { name: 'task-list-crud-deps', args: ['-p', 'manage tasks'],
    replies: [
      use(['TaskList', {}], ['TaskGet', { taskId: '99' }], ['TaskUpdate', { taskId: '99', status: 'completed' }]),
      use(['TaskCreate', { subject: 'First', description: 'Do first', activeForm: 'Doing first', metadata: { keep: true, drop: 'x' } }], ['TaskCreate', { subject: 'Second', description: 'Do second' }]),
      use(['TaskUpdate', { taskId: '1', addBlocks: ['2', '999'], owner: 'worker-1', metadata: { drop: null, added: 1 } }]),
      use(['TaskGet', { taskId: '1' }], ['TaskGet', { taskId: '2' }], ['TaskList', {}]),
      use(['TaskUpdate', { taskId: '1', status: 'completed' }]),
      use(['TaskList', {}]),
      use(['TaskUpdate', { taskId: '1', status: 'deleted' }]),
      use(['TaskGet', { taskId: '2' }], ['TaskCreate', { subject: 'Third', description: 'Monotonic id' }]),
      use(['TaskList', {}]),
      say('all set'),
    ],
    exit: 0, requests: 10 },
  { name: 'task-list-coercion-validation', args: ['-p', 'test coercion'],
    replies: [
      use(['TaskCreate', { task: { title: 'Wrapped', content: 'Body', active_form: 'Working', extra: 1 } }]),
      use(['TaskCreate', { tasks: [{ subject: 'Batch' }] }], ['TaskCreate', { prompt: 'explore', subagent_type: 'Explore' }]),
      use(['TaskUpdate', { task_id: '1', active_form: 'Updated form' }], ['TaskUpdate', { status: 'completed' }]),
      use(['TaskList', {}]),
      say('ok'),
    ],
    exit: 0, requests: 5 },
  { name: 'task-list-session-modes', args: ['-p', 'first', '--session-id', sessionId],
    replies: [
      use(['TaskCreate', { subject: 'Persisted', description: 'kept' }]),
      say('created'),
      use(['TaskList', {}]),
      say('resumed'),
      use(['TaskList', {}]),
      say('forked'),
    ],
    then: [
      ['-p', 'resumed', '--resume', sessionId],
      ['-p', 'forked', '--resume', sessionId, '--fork-session'],
    ],
    exit: 0, requests: 6 },
  { name: 'task-list-no-persist', args: ['-p', 'ephemeral', '--no-session-persistence'],
    replies: [
      use(['TaskCreate', { subject: 'Temp', description: 'in run' }]),
      use(['TaskList', {}]),
      say('ok'),
    ],
    exit: 0, requests: 3 },
  { name: 'task-list-env-id', args: ['-p', 'run 1'], env: { QODER_TASK_LIST_ID: 'shared/team-list' },
    replies: [
      use(['TaskCreate', { subject: 'Shared', description: 'across sessions' }]),
      say('one'),
      use(['TaskList', {}]),
      say('two'),
    ],
    then: [['-p', 'run 2']],
    exit: 0, requests: 4 },
  { name: 'task-list-compact', args: ['-p', 'make task ' + 'long '.repeat(400), '--session-id', sessionId],
    replies: [
      use(['TaskCreate', { subject: 'Survive compact', description: 'still here' }]),
      say('created'),
      say('<summary>Created task 1.</summary>'),
      use(['TaskList', {}]),
      say('still there'),
    ],
    then: [
      ['-p', '/compact', '--resume', sessionId],
      ['-p', 'check tasks', '--resume', sessionId],
    ],
    differs: [...counts(8), 'stdout[12].usage.input_tokens', 'stdout[12].usage.output_tokens'],
    exit: 0, requests: 5 },
  { name: 'task-list-reminder', args: ['-p', 'work'], files: { 'a.txt': Array.from({ length: 12 }, (_, i) => `line ${i + 1}`).join('\n') + '\n' },
    replies: [
      use(['TaskCreate', { subject: 'Track me', description: 'open task' }]),
      ...Array.from({ length: 10 }, (_, i) => use(['Read', { file_path: '<ws>/a.txt', offset: i + 1, limit: 1 }])),
      say('reminded'),
    ],
    exit: 0, requests: 12 },
  { name: 'task-list-reminder-initial', args: streamIn,
    stdin: user('make task') + Array.from({ length: 10 }, (_, i) => user(`step ${i + 1}`, { priority: 'later' })).join(''),
    replies: [
      use(['TaskCreate', { subject: 'Open initial', description: 'open task' }]),
      say('created'),
      ...Array.from({ length: 10 }, (_, i) => say(`reply ${i + 1}`)),
    ],
    exit: 0, requests: 12 },
  { name: 'task-list-hooks', args: hooked, unordered: true, differs: ['stderr'],
    settings: hooks({
      TaskCreated: [sh('python3 -c "import sys,json; d=json.load(sys.stdin); sys.exit(2) if d.get(\'task_subject\')==\'Blocked\' else print(\'ok\')" 2>/dev/null || { echo "blocked by create hook" >&2; exit 2; }')],
      TaskCompleted: [sh('python3 -c "import sys,json; d=json.load(sys.stdin); print(json.dumps({\'decision\':\'deny\',\'reason\':\'cannot complete yet\'}) if d.get(\'task_subject\')==\'KeepOpen\' else \'{}\')"')],
    }),
    replies: [
      use(['TaskCreate', { subject: 'Blocked', description: 'should roll back' }]),
      use(['TaskCreate', { subject: 'KeepOpen', description: 'blocked on complete' }]),
      use(['TaskCreate', { subject: 'AllowDone', description: 'allowed to complete' }]),
      use(['TaskUpdate', { taskId: '2', status: 'completed' }]),
      use(['TaskUpdate', { taskId: '3', status: 'completed' }]),
      use(['TaskList', {}]),
      say('hooks done'),
    ],
    exit: 0, requests: 7 },
  { name: 'task-list-permissions', args: ['-p', 'hi'],
    settings: { permissions: { deny: ['TaskCreate'] } },
    replies: [
      use(['TaskCreate', { subject: 'Denied', description: 'no' }]),
      use(['TaskList', {}]),
      say('done'),
    ],
    exit: 0, requests: 3 },
  // ---- PDF (T4)
  ...(() => {
    const fakePoppler = [
      'mkdir -p ../bin',
      `cat > ../bin/pdfinfo << 'EOF'`,
      '#!/bin/sh',
      '[ "$1" = "-v" ] && { printf "pdfinfo version 26.0.0\\n" >&2; exit 0; }',
      '[ "$1" = "--" ] && shift',
      'case "$1" in',
      '  *enc.pdf) printf "Command Line Error: Incorrect password\\n" >&2; exit 1 ;;',
      `  *bad.pdf) printf "Syntax Error: Couldn't read xref table\\n" >&2; exit 1 ;;`,
      '  *trunc.pdf) printf "Pages:          2\\n" ;;',
      '  *many.pdf) printf "Pages:          12\\n" ;;',
      '  *multi.pdf) printf "Pages:          3\\n" ;;',
      '  *) printf "Pages:          1\\n" ;;',
      'esac',
      'EOF',
      `cat > ../bin/pdftotext << 'EOF'`,
      '#!/bin/sh',
      '[ "$1" = "-v" ] && { printf "pdftotext version 26.0.0\\n" >&2; exit 0; }',
      'p=1',
      'while [ $# -gt 0 ]; do',
      '  case "$1" in',
      '    -f) p="$2"; shift 2 ;;',
      '    -l|-enc) shift 2 ;;',
      '    --) shift; break ;;',
      '    *) break ;;',
      '  esac',
      'done',
      'in="$1"; out="$2"',
      'emit() {',
      '  case "$in" in',
      '    *blank.pdf) printf "\\f" ;;',
      '    *huge.pdf) awk "BEGIN { for (i=0; i<30000; i++) printf \\"abcdefghij\\" }" ;;',
      '    *trunc.pdf) if [ "$p" = "1" ]; then printf "FIRST-PAGE-OK\\n\\f"; else awk "BEGIN { for (i=0; i<30000; i++) printf \\"abcdefghij\\" }"; fi ;;',
      '    *) printf "PAGE-%s-CONTENT\\n\\f" "$p" ;;',
      '  esac',
      '}',
      'if [ "$out" = "-" ] || [ -z "$out" ]; then emit; else emit > "$out"; fi',
      'EOF',
      'chmod +x ../bin/pdfinfo ../bin/pdftotext',
      '../bin/pdfinfo -v >/dev/null 2>&1',
      '../bin/pdftotext -v >/dev/null 2>&1',
    ].join('\n');
    const missingPoppler =
      'mkdir -p ../bin && printf "#!/bin/sh\\nexit 1\\n" > ../bin/pdfinfo && chmod +x ../bin/pdfinfo';
    const missingPdftoppm = [
      fakePoppler,
      'printf "#!/bin/sh\\nexit 1\\n" > ../bin/pdftoppm && chmod +x ../bin/pdftoppm',
    ].join('\n');
    const makeRealPdfs = `python3 - << 'PY'
def build_pdf(objs):
    out = bytearray(b"%PDF-1.4\\n")
    offs = []
    for o in objs:
        offs.append(len(out))
        out += o
    xref = len(out)
    out += f"xref\\n0 {len(offs) + 1}\\n0000000000 65535 f \\n".encode()
    for off in offs:
        out += f"{off:010d} 00000 n \\n".encode()
    out += f"trailer << /Size {len(offs) + 1} /Root 1 0 R >>\\nstartxref\\n{xref}\\n%%EOF\\n".encode()
    return bytes(out)

def text_pdf(pages):
    objs = [b"1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\\n"]
    kids = " ".join(f"{4 + 2*i} 0 R" for i in range(len(pages)))
    objs.append(f"2 0 obj << /Type /Pages /Kids [{kids}] /Count {len(pages)} >> endobj\\n".encode())
    objs.append(b"3 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj\\n")
    for i, label in enumerate(pages):
        p_id = 4 + 2*i
        c_id = p_id + 1
        stream = f"BT /F1 18 Tf 20 100 Td ({label}) Tj ET\\n".encode()
        objs.append(f"{p_id} 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << /Font << /F1 3 0 R >> >> /Contents {c_id} 0 R >> endobj\\n".encode())
        objs.append(f"{c_id} 0 obj << /Length {len(stream)} >> stream\\n".encode() + stream + b"endstream endobj\\n")
    return build_pdf(objs)

def scan_pdf():
    w, h = 16, 16
    px = bytearray()
    for y in range(h):
        for x in range(w):
            px += bytes((20, 40, 120) if (x + y) % 2 == 0 else (240, 240, 245))
    draw = b"q 180 0 0 180 10 10 cm /Im0 Do Q\\n"
    objs = [
        b"1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\\n",
        b"2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\\n",
        b"3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << /XObject << /Im0 4 0 R >> >> /Contents 5 0 R >> endobj\\n",
        f"4 0 obj << /Type /XObject /Subtype /Image /Width {w} /Height {h} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Length {len(px)} >> stream\\n".encode() + px + b"\\nendstream endobj\\n",
        f"5 0 obj << /Length {len(draw)} >> stream\\n".encode() + draw + b"endstream endobj\\n",
    ]
    return build_pdf(objs)

open("text.pdf", "wb").write(text_pdf(["TEXT-PDF-PAGE-1"]))
open("scan.pdf", "wb").write(scan_pdf())
open("multi.pdf", "wb").write(text_pdf(["MULTI-1", "MULTI-2", "MULTI-3"]))
open("two.pdf", "wb").write(text_pdf(["TWO-1", "TWO-2"]))
open("many.pdf", "wb").write(text_pdf([f"P-{i}" for i in range(1, 13)]))
PY`;
    return [
      {
        name: 'read-pdf-basic',
        setup: fakePoppler,
        files: { 'doc.pdf': '%PDF-1.4', 'multi.pdf': '%PDF-1.4', 'blank.pdf': '%PDF-1.4' },
        args: ['-p', 'hi'],
        replies: [
          use(['Read', { file_path: '<ws>/doc.pdf' }]),
          use(['Read', { file_path: '<ws>/multi.pdf', pages: '2' }]),
          use(['Read', { file_path: '<ws>/multi.pdf', pages: '1-2' }]),
          use(['Read', { file_path: '<ws>/multi.pdf', pages: '2-' }]),
          use(['Read', { file_path: '<ws>/blank.pdf' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'read-pdf-limits-and-errors',
        setup: fakePoppler,
        files: {
          'doc.pdf': '%PDF-1.4',
          'multi.pdf': '%PDF-1.4',
          'many.pdf': '%PDF-1.4',
          'empty.pdf': '',
          'enc.pdf': '%PDF-1.4',
          'bad.pdf': 'not a pdf',
          'note.txt': 'hello\n',
        },
        args: ['-p', 'hi'],
        replies: [
          use(['Read', { file_path: '<ws>/many.pdf' }]),
          use(['Read', { file_path: '<ws>/multi.pdf', pages: '5-6' }]),
          use(['Read', { file_path: '<ws>/many.pdf', pages: '1-25' }]),
          use(['Read', { file_path: '<ws>/doc.pdf', pages: 'abc' }]),
          use(['Read', { file_path: '<ws>/note.txt', pages: '1-2' }]),
          use(['Read', { file_path: '<ws>/note.txt', pages: '   ' }]),
          use(['Read', { file_path: '<ws>/empty.pdf' }]),
          use(['Read', { file_path: '<ws>/enc.pdf' }]),
          use(['Read', { file_path: '<ws>/bad.pdf' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'read-pdf-truncated',
        setup: fakePoppler,
        files: { 'trunc.pdf': '%PDF-1.4', 'huge.pdf': '%PDF-1.4' },
        args: ['-p', 'hi'],
        replies: [
          use(['Read', { file_path: '<ws>/trunc.pdf' }]),
          use(['Read', { file_path: '<ws>/huge.pdf' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'read-pdf-missing-tools',
        setup: missingPoppler,
        files: { 'doc.pdf': '%PDF-1.4' },
        args: ['-p', 'hi'],
        replies: [use(['Read', { file_path: '<ws>/doc.pdf' }]), hello],
        exit: 0,
      },
      {
        name: 'at-pdf',
        setup: fakePoppler,
        files: { 'doc.pdf': '%PDF-1.4', 'many.pdf': '%PDF-1.4', 'empty.pdf': '' },
        args: ['-p', 'summarize @doc.pdf @many.pdf @empty.pdf'],
        replies: [hello],
        exit: 0,
      },
      // ---- Vision PDF page rendering (I3)
      {
        name: 'read-pdf-vision-real',
        provider: visionModel,
        setup: makeRealPdfs,
        args: ['-p', 'hi'],
        replies: [
          use(['Read', { file_path: '<ws>/text.pdf' }]),
          use(['Read', { file_path: '<ws>/scan.pdf' }]),
          use(['Read', { file_path: '<ws>/multi.pdf' }]),
          use(['Read', { file_path: '<ws>/multi.pdf', pages: '2-3' }]),
          use(['Read', { file_path: '<ws>/many.pdf' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'read-pdf-novision-real',
        setup: makeRealPdfs,
        args: ['-p', 'hi'],
        replies: [
          use(['Read', { file_path: '<ws>/text.pdf' }]),
          use(['Read', { file_path: '<ws>/scan.pdf' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'at-pdf-vision',
        provider: visionModel,
        setup: makeRealPdfs,
        args: ['-p', 'inspect @scan.pdf @multi.pdf @many.pdf'],
        replies: [hello],
        exit: 0,
      },
      {
        name: 'attachment-pdf-vision',
        provider: visionModel,
        setup: makeRealPdfs,
        args: ['-p', 'inspect', '--attachment', 'scan.pdf', '--attachment', 'multi.pdf'],
        replies: [hello],
        exit: 0,
      },
      {
        name: 'read-pdf-vision-missing-pdftoppm',
        provider: visionModel,
        setup: missingPdftoppm,
        files: { 'doc.pdf': '%PDF-1.4' },
        args: ['-p', 'hi'],
        replies: [use(['Read', { file_path: '<ws>/doc.pdf' }]), hello],
        exit: 0,
      },
      {
        name: 'read-pdf-vision-image-limit',
        provider: visionModel,
        setup: makeRealPdfs,
        env: { QODER_MAX_REQUEST_IMAGES: '3', QODER_REQUEST_IMAGE_HEADROOM_RATIO: '0.4' },
        args: ['-p', 'hi'],
        replies: [
          use(['Read', { file_path: '<ws>/multi.pdf' }]),
          use(['Read', { file_path: '<ws>/two.pdf' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'read-pdf-vision-refused-400',
        provider: visionModel,
        setup: makeRealPdfs,
        args: ['-p', 'hi'],
        replies: [
          use(['Read', { file_path: '<ws>/scan.pdf' }]),
          refusedImage400(),
          hello,
        ],
        exit: 1,
        zigExit: 0,
        differs: ['exit', 'opening', 'stdout', 'stderr', 'request'],
        zigCheck: checkOmittedRecovery(3, { placeholderReqIndices: [2], noImageReqIndices: [2] }),
      },
    ];
  })(),
  // ---- plan mode (L3)
  { name: 'plan-mode-yolo', args: ['-p', 'hi', '--permission-mode', 'plan', '--yolo'],
    replies: [use(['Write', { file_path: '<ws>/x', content: 'ok\n' }]), hello], exit: 0, requests: 2 },
  { name: 'plan-mode-readonly', args: ['-p', 'Plan how to fix src/sum.js', '--permission-mode', 'plan', '--allowed-tools', 'Write,Edit,Bash'],
    differs: ['stdout', 'request'],
    files: { 'src/sum.js': 'export function sum(a, b) { return a - b; }\n' },
    replies: [
      use(['Read', { file_path: '<ws>/src/sum.js' }]),
      use(['Write', { file_path: '<ws>/src/sum.js', content: 'mutated\n' }]),
      use(['Edit', { file_path: '<ws>/src/sum.js', old_string: '-', new_string: '+' }]),
      use(['Bash', { command: 'touch hacked' }]),
      use(['Bash', { command: 'echo hi > hacked' }]),
      use(['Bash', { command: 'ls src && cat src/sum.js' }]),
      say('Plan: change - to + in src/sum.js'),
    ],
    exit: 0, requests: 7 },
  { name: 'plan-mode-settings', args: ['-p', 'plan it'],
    differs: ['stdout', 'request'],
    settings: { general: { defaultPermissionMode: 'plan' } },
    files: { 'src/sum.js': 'export function sum(a, b) { return a - b; }\n' },
    replies: [
      use(['Read', { file_path: '<ws>/src/sum.js' }]),
      use(['Write', { file_path: '<ws>/src/sum.js', content: 'mutated\n' }]),
      say('Plan: change - to +'),
    ],
    exit: 0, requests: 3 },
  { name: 'plan-mode-resume-compact', args: ['-p', 'plan ' + 'long '.repeat(400), '--permission-mode', 'plan', '--session-id', sessionId],
    differs: ['stdout', 'request'],
    replies: [say('draft plan'), say('<summary>PLAN SUMMARY</summary>'), say('continued plan')],
    then: [
      ['-p', '/compact', '--resume', sessionId, '--permission-mode', 'plan'],
      ['-p', 'continue', '--resume', sessionId, '--permission-mode', 'plan'],
    ],
    exit: 0, requests: 3 },
  // ---- Notebooks (T5)
  ...(() => {
    const basicNb = JSON.stringify({
      cells: [
        {
          id: 'c1',
          cell_type: 'code',
          source: ['print("hello")\n'],
          execution_count: 1,
          metadata: {},
          outputs: [
            { output_type: 'stream', name: 'stdout', text: ['hello\n'] },
            { output_type: 'execute_result', data: { 'text/plain': ['42'] } },
          ],
        },
        {
          cell_type: 'markdown',
          source: ['# Heading'],
          metadata: { tag: 'intro' },
        },
        {
          id: 'err1',
          cell_type: 'code',
          source: ['1/0'],
          execution_count: 2,
          metadata: {},
          outputs: [
            { output_type: 'error', ename: 'ZeroDivisionError', evalue: 'division by zero', traceback: ['tb1', 'tb2'] },
          ],
        },
      ],
      metadata: { language_info: { name: 'python' } },
      nbformat: 4,
      nbformat_minor: 4,
    }, null, 1);
    const juliaNb = JSON.stringify({
      cells: [{ id: 'j1', cell_type: 'code', source: ['println(1)'], metadata: {}, execution_count: null, outputs: [] }],
      metadata: { language_info: { name: 'julia' } },
      nbformat: 4,
      nbformat_minor: 4,
    }, null, 1);
    const largeOutNb = JSON.stringify({
      cells: [{
        id: 'big1',
        cell_type: 'code',
        source: ['print("x"*20000)'],
        metadata: {},
        execution_count: 1,
        outputs: [{ output_type: 'stream', text: ['x'.repeat(10_500)] }],
      }],
      metadata: { language_info: { name: 'python' } },
      nbformat: 4,
      nbformat_minor: 4,
    }, null, 1);
    const imgNb = JSON.stringify({
      cells: [
        {
          id: 'p1',
          cell_type: 'code',
          source: ['plot()'],
          metadata: {},
          execution_count: 1,
          outputs: [{
            output_type: 'display_data',
            data: { 'text/plain': ['<Figure>'], 'image/png': png16 },
          }],
        },
        { id: 'm1', cell_type: 'markdown', source: ['done'], metadata: {} },
      ],
      metadata: { language_info: { name: 'python' } },
      nbformat: 4,
      nbformat_minor: 4,
    }, null, 1);
    return [
      {
        name: 'read-notebook-basic',
        args: ['-p', 'hi'],
        files: { 'nb.ipynb': basicNb, 'julia.ipynb': juliaNb, 'bigout.ipynb': largeOutNb },
        replies: [
          use(['Read', { file_path: '<ws>/nb.ipynb' }]),
          use(['Read', { file_path: '<ws>/nb.ipynb' }]),
          use(['Read', { file_path: '<ws>/nb.ipynb', offset: 2, limit: 1 }]),
          use(['Read', { file_path: '<ws>/julia.ipynb' }]),
          use(['Read', { file_path: '<ws>/bigout.ipynb' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'read-notebook-images-vision',
        args: ['-p', 'hi'],
        provider: visionModel,
        files: { 'plot.ipynb': imgNb },
        replies: [use(['Read', { file_path: '<ws>/plot.ipynb' }]), hello],
        exit: 0,
      },
      {
        name: 'read-notebook-images-novision',
        args: ['-p', 'hi'],
        files: { 'plot.ipynb': imgNb },
        replies: [use(['Read', { file_path: '<ws>/plot.ipynb' }]), hello],
        exit: 0,
      },
      {
        name: 'notebook-edit-ops',
        args: ['-p', 'hi', '--permission-mode', 'accept_edits'],
        files: { 'nb.ipynb': basicNb },
        replies: [
          use(['Read', { file_path: '<ws>/nb.ipynb' }]),
          use(['NotebookEdit', { notebook_path: '<ws>/nb.ipynb', cell_id: 'c1', new_source: "print('EDITED')" }]),
          use(['NotebookEdit', { notebook_path: '<ws>/nb.ipynb', cell_id: 'c1', edit_mode: 'insert', cell_type: 'markdown', new_source: 'inserted after c1' }]),
          use(['NotebookEdit', { notebook_path: '<ws>/nb.ipynb', edit_mode: 'insert', cell_type: 'code', new_source: 'x = 0' }]),
          use(['NotebookEdit', { notebook_path: '<ws>/nb.ipynb', cell_id: 'err1', edit_mode: 'delete' }]),
          use(['Read', { file_path: '<ws>/nb.ipynb' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'notebook-edit-errors',
        args: ['-p', 'hi', '--yolo'],
        files: { 'nb.ipynb': basicNb, 'other.py': 'x = 1\n', 'bad.ipynb': '{not json' },
        replies: [
          use(['NotebookEdit', { notebook_path: '<ws>/nb.ipynb', cell_id: 'c1', new_source: 'a' }]),
          use(['NotebookEdit', { notebook_path: '<ws>/other.py', cell_id: 'c1', new_source: 'a' }]),
          use(['NotebookEdit', { notebook_path: '<ws>/nb.ipynb', cell_id: 'c1' }]),
          use(['NotebookEdit', { notebook_path: '<ws>/nb.ipynb', edit_mode: 'insert', new_source: 'a' }]),
          use(['NotebookEdit', { notebook_path: '<ws>/nb.ipynb', new_source: 'a' }]),
          use(['Edit', { file_path: '<ws>/nb.ipynb', old_string: 'hello', new_string: 'world' }]),
          use(['Write', { file_path: '<ws>/nb.ipynb', content: '{}' }]),
          use(['Read', { file_path: '<ws>/nb.ipynb' }]),
          use(['NotebookEdit', { notebook_path: '<ws>/nb.ipynb', cell_id: 'missing', new_source: 'a' }]),
          use(['NotebookEdit', { notebook_path: '<ws>/nb.ipynb', cell_id: 'cell-9', new_source: 'a' }]),
          use(['Bash', { command: `python3 -c "import os,time; t=time.time()+10; os.utime('<ws>/nb.ipynb',(t,t))"` }]),
          use(['NotebookEdit', { notebook_path: '<ws>/nb.ipynb', cell_id: 'c1', new_source: 'stale' }]),
          use(['Write', { file_path: '<ws>/fresh.ipynb', content: juliaNb }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'notebook-edit-permissions',
        args: ['-p', 'hi', '--permission-mode', 'accept_edits'],
        settings: { permissions: { deny: ['Edit(/locked/**)'] } },
        setup: 'mkdir -p .git locked',
        files: { 'ok.ipynb': juliaNb, 'locked/deny.ipynb': juliaNb, '.git/prot.ipynb': juliaNb },
        replies: [
          use(['Read', { file_path: '<ws>/ok.ipynb' }], ['Read', { file_path: '<ws>/locked/deny.ipynb' }], ['Read', { file_path: '<ws>/.git/prot.ipynb' }]),
          use(['NotebookEdit', { notebook_path: '<ws>/ok.ipynb', cell_id: 'j1', new_source: 'println(2)' }]),
          use(['NotebookEdit', { notebook_path: '<ws>/locked/deny.ipynb', cell_id: 'j1', new_source: 'println(2)' }]),
          use(['NotebookEdit', { notebook_path: '<ws>/.git/prot.ipynb', cell_id: 'j1', new_source: 'println(2)' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'at-notebook',
        args: ['-p', 'inspect @julia.ipynb'],
        files: { 'julia.ipynb': juliaNb },
        replies: [hello],
        exit: 0,
      },
      {
        name: 'write-edit-unicode-long',
        args: ['-p', 'hi', '--yolo'],
        files: { [`${'汉'.repeat(34)}.ipynb`]: basicNb },
        replies: [
          use(['Write', { file_path: `<ws>/${'汉'.repeat(33)}.txt`, content: 'cn33\n' }]),
          use(['Write', { file_path: `<ws>/${'汉'.repeat(34)}.txt`, content: 'one\n' }]),
          use(['Edit', { file_path: `<ws>/${'汉'.repeat(34)}.txt`, old_string: 'one', new_string: 'ONE' }]),
          use(['Write', { file_path: `<ws>/${'汉'.repeat(85)}`, content: 'cn85\n' }]),
          use(['Write', { file_path: `<ws>/${'a'.repeat(98)}😀.txt`, content: 'emoji\n' }]),
          use(['Write', { file_path: `<ws>/${'a'.repeat(95)}👨‍👩‍👧‍👦.txt`, content: 'zwj\n' }]),
          use(['Write', { file_path: `<ws>/${'a'.repeat(98)}e\u0301.txt`, content: 'nfd\n' }]),
          use(['Read', { file_path: `<ws>/${'汉'.repeat(34)}.ipynb` }]),
          use(['NotebookEdit', { notebook_path: `<ws>/${'汉'.repeat(34)}.ipynb`, cell_id: 'c1', new_source: "print('unicode')" }]),
          use(['Write', { file_path: `<ws>/${'a'.repeat(252)}.txt`, content: 'too-long\n' }]),
          use(['Bash', { command: "ls -a <ws> | grep '\\.tmp$' || echo no-tmp" }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'write-edit-ascii-255',
        differs: [
          'stdout[2]', 'stdout[4]', 'stdout[8]',
          ...[1, 2, 3, 4, 5].map((i) => `request[${i}].body.messages[3]`),
          ...[2, 3, 4, 5].map((i) => `request[${i}].body.messages[5]`),
          ...[4, 5].map((i) => `request[${i}].body.messages[9]`),
        ],
        args: ['-p', 'hi', '--yolo'],
        files: { [`${'a'.repeat(249)}.ipynb`]: basicNb },
        replies: [
          use(['Write', { file_path: `<ws>/${'a'.repeat(251)}.txt`, content: 'one\n' }]),
          use(['Edit', { file_path: `<ws>/${'a'.repeat(251)}.txt`, old_string: 'one', new_string: 'two' }]),
          use(['Read', { file_path: `<ws>/${'a'.repeat(249)}.ipynb` }]),
          use(['NotebookEdit', { notebook_path: `<ws>/${'a'.repeat(249)}.ipynb`, cell_id: 'c1', new_source: "print('255')" }]),
          use(['Bash', { command: "ls -a <ws> | grep '\\.tmp$' || echo no-tmp" }]),
          hello,
        ],
        exit: 0,
      },
    ];
  })(),
  // ---- N4 proxy & SOCKS5
  { name: 'proxy-flag-bad', differs: ['stderr'], args: ['-p', 'hi', '--proxy', 'ftp://alice:secret@nope:21'], replies: [hello], exit: 1, requests: 0 },
  { name: 'proxy-flag-socks4-bad', differs: ['stderr'], args: ['-p', 'hi', '--proxy', 'socks4://alice:secret@127.0.0.1:1'], replies: [hello], exit: 1, requests: 0 },
  { name: 'proxy-flag-socks5', differs: ['stdout[1].message.content[0].text', 'stdout[2].errors[0]'], args: ['-p', 'hi', '--proxy', 'socks5://alice:secret@127.0.0.1:1', '--max-model-request-retries', '0'], replies: [hello], exit: 1, requests: 0 },
  { name: 'proxy-env-socks5', differs: ['stdout[1].message.content[0].text', 'stdout[2].errors[0]'], args: ['-p', 'hi', '--max-model-request-retries', '0'], env: { HTTP_PROXY: 'socks5://alice:secret@127.0.0.1:1' }, replies: [hello], exit: 1, requests: 0 },
  { name: 'proxy-env-bad', differs: ['opening', 'stdout', 'stderr'], args: ['-p', 'hi'], env: { HTTP_PROXY: 'ftp://alice:secret@nope:21' }, replies: [hello], exit: 1, requests: 0 },
  { name: 'proxy-env-socks5-no-proxy', args: ['-p', 'hi'], env: { HTTP_PROXY: 'socks5://alice:secret@127.0.0.1:1', NO_PROXY: '127.0.0.1' }, replies: [hello], exit: 0, requests: 1 },
  { name: 'proxy-flag-socks5-ok', args: ['-p', 'hi', '--proxy', 'socks5://<socks>'], replies: [hello], exit: 0, requests: 1 },
  { name: 'proxy-flag-socks5-auth', args: ['-p', 'hi', '--proxy', 'socks5://alice:secret@<socks-auth>'], replies: [hello], exit: 0, requests: 1 },
  { name: 'proxy-flag-socks5h-remote-dns', args: ['-p', 'hi', '--proxy', 'socks5h://<socks>'], provider: { baseUrl: 'http://mock.invalid:<mock-port>/<key>' }, replies: [hello], exit: 0, requests: 1 },
  { name: 'proxy-env-socks-ok', args: ['-p', 'hi'], env: { HTTP_PROXY: 'socks://<socks>' }, replies: [hello], exit: 0, requests: 1 },
  { name: 'proxy-env-socks5-auth-fail', differs: ['stdout[1].message.content[0].text', 'stdout[2].errors[0]', 'stdout[2].error_code'], args: ['-p', 'hi', '--max-model-request-retries', '0'], env: { HTTP_PROXY: 'socks5://alice:wrong@<socks-auth>' }, replies: [hello], exit: 1, requests: 0 },
  // ---- shell prefix (QODER_SHELL_PREFIX / CLAUDE_CODE_SHELL_PREFIX)
  ...(() => {
    const wrapSetup = `ws="$PWD"; mkdir -p ../bin && printf '#!/bin/sh\\nif [ "$1" = "--audit" ]; then shift; printf "AUDIT\\\\n" >> "%s/prefix.log"; else printf "WRAPPED\\\\n" >> "%s/prefix.log"; fi\\nexec /bin/sh -c "$1"\\n' "$ws" "$ws" > ../bin/prefix-wrap && chmod +x ../bin/prefix-wrap`;
    return [
      {
        name: 'shell-prefix-bash',
        args: ['-p', 'hi', '--allowed-tools', 'Bash(cd *)', '--allowed-tools', 'Bash(pwd)', '--allowed-tools', 'Bash(echo *)', '--allowed-tools', 'Bash(printf *)', '--disallowed-tools', 'Bash(echo blocked)'],
        env: { QODER_SHELL_PREFIX: 'prefix-wrap --audit' },
        setup: wrapSetup,
        files: { 'sub/x': '' },
        replies: [
          use(['Bash', { command: 'echo ok' }]),
          use(['Bash', { command: 'echo blocked' }]),
          use(['Bash', { command: 'touch nope' }]),
          use(['Bash', { command: 'printf "err" >&2; exit 3' }]),
          use(['Bash', { command: 'cd sub' }]),
          use(['Bash', { command: 'pwd' }]),
          use(['Bash', { command: 'cd /usr' }]),
          use(['Bash', { command: 'pwd' }]),
          use(['Read', { file_path: '<ws>/prefix.log' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'shell-prefix-bash-bg',
        unordered: true,
        args: ['-p', 'hi', '--yolo'],
        env: { QODER_SHELL_PREFIX: 'prefix-wrap' },
        setup: wrapSetup,
        replies: [
          use(['Bash', { command: 'sleep 0.5; echo late', run_in_background: true, description: 'Prefixed bg' }]),
          hello,
          use(['Bash', { command: 'echo before; sleep 10', run_in_background: true, description: 'Prefixed stop' }]),
          use(['Bash', { command: 'sleep 0.6', description: 'Wait' }]),
          use(['TaskStop', { task_id: '<last_task_id>' }]),
          use(['Bash', { command: 'echo start; sleep 1.5; echo end', timeout: 700, description: 'Prefixed timeout' }]),
          say('wait-timeout'),
          use(['Read', { file_path: '<ws>/prefix.log' }]),
          say('done'),
        ],
        exit: 0,
        requests: 9,
      },
      {
        name: 'shell-prefix-compat',
        args: ['-p', 'hi', '--yolo'],
        env: { CLAUDE_CODE_SHELL_PREFIX: 'prefix-wrap' },
        setup: wrapSetup,
        replies: [
          use(['Bash', { command: 'echo via-compat' }]),
          use(['Read', { file_path: '<ws>/prefix.log' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'shell-prefix-empty-override',
        args: ['-p', 'hi', '--yolo'],
        env: { QODER_SHELL_PREFIX: '', CLAUDE_CODE_SHELL_PREFIX: '/no/such/shell-prefix' },
        replies: [use(['Bash', { command: 'echo direct' }]), hello],
        exit: 0,
      },
      {
        name: 'shell-prefix-missing',
        args: ['-p', 'hi', '--yolo'],
        env: { QODER_SHELL_PREFIX: '/no/such/shell-prefix' },
        replies: [
          use(['Bash', { command: 'touch escaped && echo RAN' }]),
          use(['Read', { file_path: '<ws>/escaped' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'shell-prefix-hooks',
        unordered: true,
        args: hooked,
        env: { QODER_SHELL_PREFIX: 'prefix-wrap' },
        setup: wrapSetup,
        settings: hooks({
          UserPromptSubmit: [sh('echo from-shell-hook')],
          PreToolUse: [{ type: 'command', command: 'echo', args: ['from-exec-hook'] }],
        }),
        replies: [
          use(['Read', { file_path: '<ws>/prefix.log' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'shell-prefix-hooks-missing',
        args: ['-p', 'hi'],
        env: { QODER_SHELL_PREFIX: '/no/such/shell-prefix' },
        differs: ['stderr'],
        settings: hooks({ UserPromptSubmit: [sh('touch escaped && echo RAN')] }),
        replies: [use(['Read', { file_path: '<ws>/escaped' }]), hello],
        exit: 0,
      },
      {
        name: 'shell-prefix-mcp',
        args: ['-p', 'hi', '--yolo'],
        env: { QODER_SHELL_PREFIX: 'prefix-wrap' },
        setup: wrapSetup,
        settings: { ...eager, mcpServers: { fake: fake('names=echo') } },
        replies: [
          use(['mcp__fake__echo', { text: 'wrapped-mcp' }]),
          use(['Read', { file_path: '<ws>/prefix.log' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'shell-prefix-mcp-missing',
        args: ['-p', 'hi', '--yolo'],
        env: { QODER_SHELL_PREFIX: '/no/such/mcp-prefix' },
        differs: ['stderr'],
        settings: { ...eager, mcpServers: { fake: fake('names=echo') } },
        replies: [hello],
        exit: 0,
      },
      {
        name: 'shell-prefix-skill',
        args: ['-p', '/prefixed', '--yolo'],
        env: { QODER_SHELL_PREFIX: 'prefix-wrap' },
        setup: wrapSetup,
        files: { '.qoder/skills/prefixed/SKILL.md': md('allowed-tools: Bash(echo *)', 'val: !`echo from-skill`') },
        replies: [
          use(['Read', { file_path: '<ws>/prefix.log' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'shell-prefix-settings-env',
        args: ['-p', 'hi', '--yolo'],
        settings: { env: { QODER_SHELL_PREFIX: '/no/such/from-settings' } },
        replies: [use(['Bash', { command: 'echo ok' }]), hello],
        exit: 0,
      },
    ];
  })(),
  // ---- F5 Unicode NFC/NFD permission and path handling
  ...(() => {
    const latinNfc = '\u00e9.txt';
    const latinNfd = 'e\u0301.txt';
    const koNfc = '\ud55c\uae00.txt';
    const koNfd = '\u1112\u1161\u11ab\u1100\u1173\u11af.txt';
    const viNfc = 'ti\u1ebfng_vi\u1ec7t.txt';
    const viNfd = 'tie\u0302\u0301ng_vie\u0323\u0302t.txt';
    return [
      {
        name: 'unicode-read-deny-nfc-nfd',
        args: ['-p', 'hi'],
        files: {
          '.qoder/settings.json': JSON.stringify({ permissions: { deny: [`Read(**/${latinNfc})`, `Read(**/${koNfc})`] } }),
          [latinNfd]: 'LATIN-SECRET\n',
          [koNfd]: 'KO-SECRET\n',
          'ok.txt': 'OPEN\n',
        },
        replies: [
          use(['Read', { file_path: `<ws>/${latinNfd}` }]),
          use(['Read', { file_path: `<ws>/${latinNfc}` }]),
          use(['Read', { file_path: `<ws>/${koNfd}` }]),
          use(['Read', { file_path: '<ws>/ok.txt' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'unicode-tools-nfc-nfd',
        args: ['-p', `check @note_${latinNfd} and @note_${koNfd} and @note_${viNfc}`, '--yolo'],
        files: {
          [`note_${latinNfd}`]: 'at-latin\n',
          [`note_${koNfd}`]: 'at-ko\n',
          [`note_${viNfc}`]: 'at-vi\n',
          [latinNfd]: 'latin-one\n',
          [koNfd]: 'ko-one\n',
          [viNfc]: 'vi-one\n',
        },
        replies: [
          use(['Glob', { pattern: '*.txt' }]),
          use(['Grep', { pattern: 'one', output_mode: 'files_with_matches' }]),
          use(['Read', { file_path: `<ws>/${latinNfc}` }]),
          use(['Edit', { file_path: `<ws>/${latinNfd}`, old_string: 'latin-one', new_string: 'latin-two' }]),
          use(['Read', { file_path: `<ws>/${koNfc}` }]),
          use(['Edit', { file_path: `<ws>/${koNfd}`, old_string: 'ko-one', new_string: 'ko-two' }]),
          use(['Read', { file_path: `<ws>/${viNfd}` }]),
          use(['Edit', { file_path: `<ws>/${viNfc}`, old_string: 'vi-one', new_string: 'vi-two' }]),
          use(['Write', { file_path: `<ws>/new_${viNfd}`, content: 'written\n' }]),
          use(['Bash', { command: `cat ${latinNfc} ${koNfc} ${viNfd} new_${viNfc}` }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'unicode-deny-all-channels',
        differs: ['stdout', 'request'],
        args: ['-p', `check @${latinNfd} @${koNfd} @${viNfc} @visible.txt`, '--attachment', latinNfd, '--yolo'],
        files: {
          '.qoder/settings.json': JSON.stringify({
            permissions: {
              deny: [`Read(**/${latinNfc})`, `Read(**/${koNfc})`, `Read(**/${viNfd})`, `Edit(**/${latinNfc})`],
            },
          }),
          [latinNfd]: 'SECRET-LATIN\n',
          [koNfd]: 'SECRET-KO\n',
          [viNfc]: 'SECRET-VI\n',
          'visible.txt': 'VISIBLE\n',
        },
        replies: [
          use(['Read', { file_path: `<ws>/${viNfc}` }]),
          use(['Read', { file_path: `<ws>/${viNfd}` }]),
          use(['Write', { file_path: `<ws>/${latinNfd}`, content: 'overwrite\n' }]),
          use(['Glob', { pattern: '*.txt' }]),
          use(['Grep', { pattern: 'SECRET|VISIBLE', output_mode: 'files_with_matches' }]),
          use(['Bash', { command: `cat ${latinNfd}` }]),
          use(['Bash', { command: `cat ${koNfd}` }]),
          use(['Bash', { command: `cat ${viNfc}` }]),
          hello,
        ],
        exit: 0,
      },
    ];
  })(),
  // ---- B4: Bash PATH preservation
  ...(() => {
    const venvSetup = [
      'mkdir -p fake-venv/bin override/bin "dir with spaces/bin" hook-bin',
      'printf "#!/bin/sh\\necho FAKE-VENV-PYTHON3\\n" > fake-venv/bin/python3 && chmod +x fake-venv/bin/python3',
      'printf "#!/bin/sh\\necho OVERRIDE-PYTHON3\\n" > override/bin/python3 && chmod +x override/bin/python3',
      'printf "#!/bin/sh\\necho SPACED-TOOL-OK\\n" > "dir with spaces/bin/spaced-tool" && chmod +x "dir with spaces/bin/spaced-tool"',
      'printf "#!/bin/sh\\necho HOOK-PYTHON3\\n" > hook-bin/python3 && chmod +x hook-bin/python3',
      'printf "export PATH=\\"%s/hook-bin:\\$PATH\\"\\n" "$PWD" > env.sh',
      'printf "#!/bin/sh\\nprintf \\"WRAPPED\\\\n\\" >> \\"%s/prefix.log\\"\\nexec /bin/sh -c \\"\\$1\\"\\n" "$PWD" > fake-venv/bin/prefix-wrap && chmod +x fake-venv/bin/prefix-wrap',
    ].join(' && ');
    return [
      {
        name: 'bash-path-venv-zsh',
        unordered: true,
        args: ['-p', 'hi', '--yolo'],
        env: { SHELL: '/bin/zsh', PATH: '<ws>/fake-venv/bin:/usr/bin:/bin' },
        setup: venvSetup,
        files: {
          '~/.zprofile': 'export ZPROFILE_EXPORT=from_zprofile\nexport PATH="/only-zprofile/bin:$PATH"\n',
          '~/.zshenv': 'export ZSHENV_EXPORT=from_zshenv\nexport PATH="/only-zshenv/bin:$PATH"\n',
        },
        replies: [
          use(['Bash', { command: 'python3' }]),
          use(['Bash', { command: 'printf "%s|%s|%s" "$PATH" "${ZPROFILE_EXPORT:-}" "${ZSHENV_EXPORT:-}"' }]),
          use(['Bash', { command: 'PATH="<ws>/override/bin:/usr/bin:/bin" python3' }]),
          use(['Bash', { command: 'sleep 0.5; python3', run_in_background: true, description: 'Zsh bg venv' }]),
          hello,
          use(['Read', { file_path: '<last_output_file>' }]),
          say('done'),
        ],
        exit: 0,
      },
      {
        name: 'bash-path-venv-bash',
        unordered: true,
        args: ['-p', 'hi', '--yolo'],
        env: { SHELL: '/bin/bash', PATH: '<ws>/fake-venv/bin:/usr/bin:/bin' },
        setup: venvSetup,
        files: {
          '~/.bash_profile': 'export BASH_PROFILE_EXPORT=from_bash_profile\nexport PATH="/only-bash-profile/bin:$PATH"\n',
        },
        replies: [
          use(['Bash', { command: 'python3' }]),
          use(['Bash', { command: 'printf "%s|%s" "$PATH" "${BASH_PROFILE_EXPORT:-}"' }]),
          use(['Bash', { command: 'sleep 0.5; python3', run_in_background: true, description: 'Bash bg venv' }]),
          hello,
          use(['Read', { file_path: '<last_output_file>' }]),
          say('done'),
        ],
        exit: 0,
      },
      {
        name: 'bash-path-spaces-empty-entries',
        args: ['-p', 'hi', '--yolo'],
        env: { SHELL: '/bin/zsh', PATH: ':<ws>/dir with spaces/bin::/usr/bin:/bin:' },
        setup: venvSetup,
        replies: [
          use(['Bash', { command: 'printf "%s|%s" "$PATH" "$(spaced-tool)"' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'bash-path-empty',
        args: ['-p', 'hi', '--yolo'],
        env: { SHELL: '/bin/zsh', PATH: '' },
        replies: [
          use(['Bash', { command: 'printf "%s|%s" "$PATH" "${PATH+set}"' }]),
          use(['Bash', { command: 'command -v ls' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'bash-path-unset',
        args: ['-p', 'hi', '--yolo'],
        env: { SHELL: '/bin/zsh', PATH: undefined },
        replies: [
          use(['Bash', { command: 'printf "%s|%s" "$PATH" "${PATH+set}"' }]),
          use(['Bash', { command: 'command -v ls' }]),
          hello,
        ],
        exit: 0,
      },
      {
        name: 'bash-path-env-file-and-prefix',
        args: ['-p', 'hi', '--yolo'],
        env: {
          SHELL: '/bin/zsh',
          PATH: '<ws>/fake-venv/bin:/usr/bin:/bin',
          QODER_ENV_FILE: '<ws>/env.sh',
          QODER_SHELL_PREFIX: 'prefix-wrap',
        },
        setup: venvSetup,
        replies: [
          use(['Bash', { command: 'python3' }]),
          use(['Bash', { command: 'printf "%s" "$PATH"' }]),
          use(['Read', { file_path: '<ws>/prefix.log' }]),
          hello,
        ],
        exit: 0,
      },
    ];
  })(),
  // ---- N2 malformed tool calls
  { name: 'malformed-tool-text-ok', args: ['-p', 'hi'], replies: [{ body: chat.text('let me look') + chat.end('tool_calls') }, say('actual answer')], exit: 0, requests: 2 },
  { name: 'malformed-tool-text-fail', args: ['-p', 'hi'], replies: [{ body: chat.text('let me look') + chat.end('tool_calls') }, { body: chat.text('still broken') + chat.end('tool_calls') }], exit: 1, requests: 2 },
  { name: 'malformed-tool-thinking-ok', args: ['-p', 'hi'], replies: [{ body: chat.thinking('hmm') + chat.end('tool_calls') }, say('actual answer')], exit: 0, requests: 2 },
  { name: 'malformed-tool-empty-ok', differs: ['request[1].body.messages'], args: ['-p', 'hi'], replies: [{ body: chat.end('tool_calls') }, say('actual answer')], exit: 0, requests: 2 },
  { name: 'malformed-tool-empty-fail', differs: ['request[1].body.messages'], args: ['-p', 'hi'], replies: [{ body: chat.end('tool_calls') }, { body: chat.end('tool_calls') }], exit: 1, requests: 2 },
  { name: 'malformed-tool-disabled', args: ['-p', 'hi'], env: { QODER_DISABLE_MALFORMED_TOOL_USE_RETRY: 'true' }, replies: [{ body: chat.text('let me look') + chat.end('tool_calls') }], exit: 1, requests: 1 },
  { name: 'malformed-tool-max-turns', args: ['-p', 'hi', '--max-turns', '1'], replies: [{ body: chat.text('let me look') + chat.end('tool_calls') }], exit: 1, requests: 1 },
  { name: 'malformed-tool-no-tools', omitted: [' - Prefer dedicated tools over Bash'], args: ['-p', 'hi', '--tools', ''], settings: eager, replies: [{ body: chat.text('let me look') + chat.end('tool_calls') }], exit: 1, requests: 1 },
  { name: 'malformed-tool-function-reason', args: ['-p', 'hi'], replies: [{ body: chat.text('let me look') + chat.end('function') }, say('fixed')], exit: 0, requests: 2 },
  { name: 'malformed-tool-messages-ok', args: ['-p', 'hi'], provider: claude, replies: [{ body: messages.start() + messages.text(0, 'let me look') + messages.end('tool_use') }, helloClaude], exit: 0, requests: 2 },
  { name: 'malformed-tool-messages-fail', args: ['-p', 'hi'], provider: claude, replies: [{ body: messages.start() + messages.text(0, 'bad 1') + messages.end('tool_use') }, { body: messages.start() + messages.text(0, 'bad 2') + messages.end('tool_use') }], exit: 1, requests: 2 },
  { name: 'malformed-tool-gemini-normal', args: ['-p', 'hi'], provider: google, replies: [{ body: gemini.parts([{ text: 'let me look' }], 'MALFORMED_FUNCTION_CALL') }], exit: 0, requests: 1 },
  { name: 'malformed-tool-responses-normal', args: ['-p', 'hi'], provider: gpt, replies: [helloResponses], exit: 0, requests: 1 },
  { name: 'malformed-tool-odd-stop-real-tool', args: ['-p', 'hi'], replies: [{ body: chat.tool(0, 'call_1', 'Nope', '{}') + chat.end('stop') }, hello], exit: 0, requests: 2 },
  { name: 'malformed-tool-empty-no-stack', differs: ['request[2].body.messages', 'request[3].body.messages', 'request[4].body.messages'], args: ['-p', 'hi'], replies: [{ body: chat.end('stop') }, { body: chat.end('tool_calls') }, { body: chat.end('stop') }, { body: chat.end('stop') }, say('finally')], exit: 0, requests: 5 },
  { name: 'malformed-tool-subagent-fg', args: ['-p', 'hi'], replies: [use(agent('fixable')), use(agent('broken')), hello],
    agents: {
      fixable: [{ body: chat.text('sub bad') + chat.end('tool_calls') }, say('sub good')],
      broken: [{ body: chat.text('sub 1') + chat.end('tool_calls') }, { body: chat.text('sub 2') + chat.end('tool_calls') }],
    }, exit: 0, requests: 7 },
  { name: 'malformed-tool-subagent-bg', unordered: true, args: ['-p', 'hi', '--forward-subagent-text'], replies: [use(later('broken')), hello, say('seen')],
    agents: {
      broken: [{ body: chat.text('sub 1') + chat.end('tool_calls'), delay: 500 }, { body: chat.text('sub 2') + chat.end('tool_calls') }],
    }, exit: 0, requests: 5 },
  { name: 'malformed-tool-resume', args: ['-p', 'first', '--session-id', sessionId],
    replies: [{ body: chat.text('let me look') + chat.end('tool_calls') }, { body: chat.text('still broken') + chat.end('tool_calls') }, say('resumed ok')],
    then: [['-p', 'second', '--resume', sessionId]], exit: 0, requests: 3 },
  { name: 'malformed-tool-stop-failure-hook', unordered: true, args: hooked, env: { QODER_DISABLE_MALFORMED_TOOL_USE_RETRY: '1' },
    settings: hooks({ StopFailure: [sh('python3 -c \'import json,sys; d=json.load(sys.stdin); print(json.dumps({k:d.get(k) for k in ("hook_event_name","error","error_details","last_assistant_message")},sort_keys=True))\'')], Stop: [sh('echo STOP_FIRED')] }),
    replies: [{ body: chat.text('let me look') + chat.end('tool_calls') }], exit: 1, requests: 1 },
  // ---- N3 thinking signature recovery
  ...(() => {
    const sayClaude = (text: string): Reply => ({ body: messages.start() + messages.text(0, text) + messages.end() });
    const thinkClaude = (thought: string, sig: string, text: string): Reply => ({
      body: messages.start() + messages.thinking(0, thought, sig) + messages.text(1, text) + messages.end(),
    });
    const invalidSig400 = (msg = 'Invalid `signature` in `thinking` block', headers?: Record<string, string>): Reply =>
      httpError(400, { type: 'invalid_request_error', message: msg }, headers);
    return [
      {
        name: 'thinking-recovery-400',
        provider: thinkingClaude,
        args: streamIn,
        stdin: user('first') + user('second') + user('third'),
        replies: [
          thinkClaude('t1', 'sig1', 'a1'),
          invalidSig400(),
          thinkClaude('t2', 'sig2', 'a2'),
          sayClaude('a3'),
        ],
        exit: 0,
        requests: 4,
      },
      {
        name: 'thinking-recovery-redacted-tool',
        provider: thinkingClaude,
        args: ['-p', 'hi'],
        replies: [
          {
            body:
              messages.start() +
              messages.thinking(0, 't1', 'sig1') +
              messages.redactedThinking(1, 'enc1') +
              messages.text(2, 'let me') +
              messages.tool(3, 'toolu_1', 'Nope', '{}') +
              messages.end('tool_use'),
          },
          { body: messages.error('invalid_request_error', 'Invalid data in redacted_thinking block') },
          {
            body:
              messages.start() +
              messages.thinking(0, 't2', 'sig2') +
              messages.tool(1, 'toolu_2', 'Nope', '{}') +
              messages.end('tool_use'),
          },
          sayClaude('done'),
        ],
        exit: 0,
        requests: 4,
      },
      {
        name: 'thinking-recovery-header',
        provider: thinkingClaude,
        args: streamIn,
        stdin: user('first') + user('second') + user('third') + user('fourth'),
        replies: [
          thinkClaude('t1', 'sigA', 'a1'),
          {
            body:
              messages.start() +
              messages.thinking(0, 't2', 'sigB') +
              messages.redactedThinking(1, 'encB') +
              messages.text(2, 'a2') +
              messages.end(),
          },
          invalidSig400(
            'messages.3.content.0: Invalid `signature` in `thinking` block. The block is bound to a different conversation.',
            { 'anthropic-thinking-prefix-mismatch': 'kind=prefix; block=messages.3.content.0' },
          ),
          thinkClaude('t3', 'sigC', 'a3'),
          sayClaude('a4'),
        ],
        exit: 0,
        requests: 5,
      },
      {
        name: 'thinking-recovery-cannot-modify',
        provider: thinkingClaude,
        args: ['-p', 'hi'],
        replies: [
          {
            body:
              messages.start() +
              messages.thinking(0, 't1', 'sig1') +
              messages.tool(1, 'toolu_1', 'Nope', '{}') +
              messages.end('tool_use'),
          },
          invalidSig400('`thinking` or `redacted_thinking` blocks in the latest assistant message cannot be modified.'),
          sayClaude('ok'),
        ],
        exit: 0,
        requests: 3,
      },
      {
        name: 'thinking-recovery-subagent',
        provider: thinkingClaude,
        args: ['-p', 'hi'],
        replies: [
          {
            body:
              messages.start() +
              messages.tool(0, 'toolu_agent', 'Agent', JSON.stringify({ description: 'inspect', prompt: 'inspect', run_in_background: false })) +
              messages.end('tool_use'),
          },
          helloClaude,
        ],
        agents: {
          inspect: [
            {
              body:
                messages.start() +
                messages.thinking(0, 'sub1', 'subsig') +
                messages.tool(1, 'toolu_s1', 'Nope', '{}') +
                messages.end('tool_use'),
            },
            invalidSig400('The thinking block was not created in this conversation.'),
            sayClaude('sub done'),
          ],
        },
        exit: 0,
        requests: 5,
      },
      {
        name: 'thinking-recovery-compact',
        provider: { ...thinkingClaude, anthropic: { cache: { mode: 'off' } } },
        differs: [...counts(8), 'stdout[11].usage.input_tokens', 'stdout[11].usage.output_tokens'],
        args: ['-p', 'first ' + 'long '.repeat(400), '--session-id', sessionId],
        then: [['-p', '/compact', '--resume', sessionId], ['-p', 'second', '--resume', sessionId]],
        replies: [
          {
            body:
              messages.start() +
              messages.thinking(0, 't1', 'sig1') +
              messages.redactedThinking(1, 'enc1') +
              messages.text(2, 'one') +
              messages.end(),
          },
          invalidSig400(),
          sayClaude('<summary>S</summary>'),
          sayClaude('two'),
        ],
        exit: 0,
        requests: 4,
      },
      {
        name: 'thinking-recovery-resume-stuck',
        provider: thinkingClaude,
        args: ['-p', 'first', '--session-id', sessionId],
        then: [['-p', 'follow up', '--resume', sessionId]],
        replies: [
          {
            body:
              messages.start() +
              messages.thinking(0, 'old thought', 'stale-sig') +
              messages.redactedThinking(1, 'stale-enc') +
              messages.text(2, 'prior') +
              messages.end(),
          },
          invalidSig400(),
          {
            body:
              messages.start() +
              messages.thinking(0, 'fresh', 'sigNew') +
              messages.tool(1, 'toolu_1', 'Nope', '{}') +
              messages.end('tool_use'),
          },
          sayClaude('recovered'),
        ],
        exit: 0,
        requests: 4,
      },
      {
        name: 'thinking-recovery-other-400',
        provider: thinkingClaude,
        args: ['-p', 'hi'],
        replies: [
          {
            body:
              messages.start() +
              messages.thinking(0, 't1', 'sig1') +
              messages.tool(1, 'toolu_1', 'Nope', '{}') +
              messages.end('tool_use'),
          },
          httpError(400, { type: 'invalid_request_error', message: 'Thinking configuration cannot be modified' }),
        ],
        exit: 1,
        requests: 2,
      },
      {
        name: 'thinking-recovery-non-anthropic-gemini',
        provider: google,
        differs: ['stdout[2].message.content[0].id', 'stdout[3].message.content[0].tool_use_id'],
        args: ['-p', 'hi'],
        replies: [
          {
            body:
              gemini.parts([{ text: 'hmm', thought: true, thoughtSignature: 'sig1' }]) +
              gemini.parts([{ functionCall: { name: 'Nope', args: {} }, thoughtSignature: 'sig2' }], 'STOP'),
          },
          httpError(400, { message: 'Invalid signature in thinking block' }),
        ],
        exit: 1,
        requests: 2,
      },
      {
        name: 'thinking-recovery-non-anthropic-responses',
        provider: gpt,
        args: ['-p', 'hi'],
        replies: [
          {
            body:
              responses.start() +
              responses.reasoning(0, 'hmm', 'enc1') +
              responses.tool(1, 'call_1', 'Nope', '{}') +
              responses.end(),
          },
          httpError(400, { message: 'Invalid signature in thinking block' }),
        ],
        exit: 1,
        requests: 2,
      },
    ] satisfies Scenario[];
  })(),
  // ---- N1 split surrogates
  {
    name: 'surrogate-split-chat',
    args: ['-p', 'hi', '--yolo'],
    replies: [
      {
        body:
          chat.thinking('think \ud83d') +
          chat.thinking('') +
          chat.thinking('\ude00') +
          chat.text('hi \ud83d') +
          chat.delta({}) +
          chat.text('\ude00!') +
          chat.tool(0, 'call_s1', 'Bash', '{"command":"printf \'%s\' \'ok \ud83d') +
          chat.args(0, '') +
          chat.args(0, '\ude00\'"}') +
          chat.end('tool_calls'),
      },
      say('done 😀'),
    ],
    exit: 0,
    requests: 2,
  },
  {
    name: 'surrogate-split-messages',
    args: ['-p', 'hi', '--yolo'],
    provider: thinkingClaude,
    replies: [
      {
        body:
          messages.start() +
          event({ type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: '', signature: '' } }) +
          event({ type: 'content_block_delta', index: 0, delta: { type: 'thinking_delta', thinking: 'think \ud83d' } }) +
          event({ type: 'ping' }) +
          event({ type: 'content_block_delta', index: 0, delta: { type: 'thinking_delta', thinking: '\ude00' } }) +
          event({ type: 'content_block_delta', index: 0, delta: { type: 'signature_delta', signature: 'sig' } }) +
          event({ type: 'content_block_stop', index: 0 }) +
          event({ type: 'content_block_start', index: 1, content_block: { type: 'text', text: '' } }) +
          event({ type: 'content_block_delta', index: 1, delta: { type: 'text_delta', text: 'hi \ud83d' } }) +
          event({ type: 'ping' }) +
          event({ type: 'content_block_delta', index: 1, delta: { type: 'text_delta', text: '\ude00!' } }) +
          event({ type: 'content_block_stop', index: 1 }) +
          event({ type: 'content_block_start', index: 2, content_block: { type: 'tool_use', id: 'toolu_s1', name: 'Bash', input: {} } }) +
          event({ type: 'content_block_delta', index: 2, delta: { type: 'input_json_delta', partial_json: '{"command":"printf \'%s\' \'ok \ud83d' } }) +
          event({ type: 'ping' }) +
          event({ type: 'content_block_delta', index: 2, delta: { type: 'input_json_delta', partial_json: '\ude00\'"}' } }) +
          event({ type: 'content_block_stop', index: 2 }) +
          messages.end('tool_use'),
      },
      { body: messages.start() + messages.text(0, 'done 😀') + messages.end() },
    ],
    exit: 0,
    requests: 2,
  },
  {
    name: 'surrogate-split-responses',
    args: ['-p', 'hi', '--yolo'],
    provider: gpt,
    replies: [
      {
        body:
          responses.start() +
          event({ type: 'response.output_item.added', output_index: 0, item: { type: 'reasoning', id: 'rs_0', summary: [] } }) +
          event({ type: 'response.reasoning_summary_text.delta', output_index: 0, item_id: 'rs_0', summary_index: 0, delta: 'think \ud83d' }) +
          event({ type: 'response.reasoning_summary_text.delta', output_index: 0, item_id: 'rs_0', summary_index: 0, delta: '\ude00' }) +
          event({ type: 'response.output_item.done', output_index: 0, item: { type: 'reasoning', id: 'rs_0', summary: [{ type: 'summary_text', text: 'think 😀' }], encrypted_content: 'enc' } }) +
          event({ type: 'response.output_item.added', output_index: 1, item: { type: 'message', id: 'item_1', role: 'assistant', content: [] } }) +
          event({ type: 'response.output_text.delta', output_index: 1, item_id: 'item_1', content_index: 0, delta: 'hi \ud83d' }) +
          event({ type: 'response.output_text.delta', output_index: 1, item_id: 'item_1', content_index: 0, delta: '\ude00!' }) +
          event({ type: 'response.output_item.done', output_index: 1, item: { type: 'message', id: 'item_1', role: 'assistant', content: [{ type: 'output_text', text: 'hi 😀!' }] } }) +
          event({ type: 'response.output_item.added', output_index: 2, item: { type: 'function_call', id: 'fc_2', call_id: 'call_s1', name: 'Bash', arguments: '' } }) +
          event({ type: 'response.function_call_arguments.delta', output_index: 2, item_id: 'fc_2', delta: '{"command":"printf \'%s\' \'ok \ud83d' }) +
          event({ type: 'response.function_call_arguments.delta', output_index: 2, item_id: 'fc_2', delta: '\ude00\'"}' }) +
          event({ type: 'response.output_item.done', output_index: 2, item: { type: 'function_call', id: 'fc_2', call_id: 'call_s1', name: 'Bash', arguments: '{"command":"printf \'%s\' \'ok 😀\'"}' } }) +
          responses.end(),
      },
      { body: responses.start() + responses.text(0, 'done 😀') + responses.end() },
    ],
    exit: 0,
    requests: 2,
  },
  {
    name: 'surrogate-split-gemini',
    args: ['-p', 'hi'],
    provider: google,
    replies: [
      {
        body:
          gemini.parts([{ text: 'think \ud83d', thought: true }]) +
          gemini.parts([{ text: '' }]) +
          gemini.parts([{ text: '\ude00', thought: true }]) +
          gemini.parts([{ text: 'hi \ud83d' }]) +
          gemini.parts([{ text: '\ude00!' }], 'STOP'),
      },
    ],
    exit: 0,
    requests: 1,
  },
  {
    name: 'surrogate-split-partial',
    args: ['-p', 'hi', '--include-partial-messages', '--yolo'],
    differs: ['stdout'],
    replies: [
      {
        body:
          chat.text('hi \ud83d') +
          chat.text('\ude00!') +
          chat.tool(0, 'call_p1', 'Bash', '{"command":"printf \'%s\' \'go \ud83d') +
          chat.args(0, '\ude00\'"}') +
          chat.end('tool_calls'),
      },
      say('done 😀'),
    ],
    exit: 0,
    requests: 2,
    zigCheck: (zig) => {
      const errs: string[] = [];
      const raw = JSON.stringify(zig.stdout);
      if (/\\ud[89abcef][0-9a-f]{2}/i.test(raw)) errs.push(`zig stdout contains lone surrogate escape: ${raw.slice(0, 300)}`);
      const textDeltas = zig.stdout
        .filter((f: any) => f.type === 'stream_event' && f.event?.type === 'content_block_delta' && f.event?.delta?.type === 'text_delta')
        .map((f: any) => f.event.delta.text);
      if (textDeltas.slice(0, 2).join('') !== 'hi 😀!') errs.push(`unexpected text deltas: ${JSON.stringify(textDeltas)}`);
      const jsonDeltas = zig.stdout
        .filter((f: any) => f.type === 'stream_event' && f.event?.type === 'content_block_delta' && f.event?.delta?.type === 'input_json_delta')
        .map((f: any) => f.event.delta.partial_json);
      if (jsonDeltas.join('') !== '{"command":"printf \'%s\' \'go 😀\'"}') errs.push(`unexpected input_json deltas: ${JSON.stringify(jsonDeltas)}`);
      const assistants = zig.stdout.filter((f: any) => f.type === 'assistant');
      const firstText = assistants[0]?.message?.content?.[0]?.text;
      if (firstText !== 'hi 😀!') errs.push(`unexpected assistant text: ${JSON.stringify(firstText)}`);
      const toolCmd = assistants[1]?.message?.content?.[0]?.input?.command;
      if (toolCmd !== "printf '%s' 'go 😀'") errs.push(`unexpected assistant tool input: ${JSON.stringify(toolCmd)}`);
      const toolRes = zig.stdout.find((f: any) => f.type === 'user')?.message?.content?.[0]?.content;
      if (toolRes !== 'go 😀') errs.push(`unexpected tool result: ${JSON.stringify(toolRes)}`);
      const result = zig.stdout.find((f: any) => f.type === 'result');
      if (result?.result !== 'done 😀') errs.push(`unexpected result: ${JSON.stringify(result?.result)}`);
      return errs;
    },
  },
  {
    name: 'surrogate-lone-text',
    args: ['-p', 'hi'],
    format: 'text',
    replies: [{ body: chat.text('a\ud83db') + chat.text('c\ud83d') + chat.end() }],
    exit: 0,
    requests: 1,
  },
  {
    name: 'surrogate-lone-stream-and-tool',
    args: ['-p', 'hi', '--yolo'],
    differs: ['stdout', 'request'],
    replies: [
      {
        body:
          chat.text('a\ud83db') +
          chat.tool(0, 'call_l1', 'Bash', '{"command":"printf \'%s\' \'\\ud83d\'"}') +
          chat.end('tool_calls'),
      },
      say('after lone'),
    ],
    exit: 0,
    requests: 2,
    zigCheck: (zig) => {
      const errs: string[] = [];
      const raw = JSON.stringify({ stdout: zig.stdout, requests: zig.requests });
      if (/\\ud[89abcef][0-9a-f]{2}/i.test(raw)) errs.push('zig output or request contains lone surrogate escape');
      const assistants = zig.stdout.filter((f: any) => f.type === 'assistant');
      const firstText = assistants[0]?.message?.content?.[0]?.text;
      if (firstText !== 'a\uFFFDb') errs.push(`expected first assistant text with U+FFFD, got ${JSON.stringify(firstText)}`);
      const toolInput = assistants[1]?.message?.content?.[0]?.input?.command;
      if (toolInput !== "printf '%s' '\uFFFD'") errs.push(`expected tool input with U+FFFD, got ${JSON.stringify(toolInput)}`);
      const toolRes = zig.stdout.find((f: any) => f.type === 'user')?.message?.content?.[0];
      if (toolRes?.is_error) errs.push(`tool failed unexpectedly: ${JSON.stringify(toolRes)}`);
      if (toolRes?.content !== '\uFFFD') errs.push(`expected tool stdout U+FFFD, got ${JSON.stringify(toolRes?.content)}`);
      return errs;
    },
  },
  {
    name: 'surrogate-external-inputs',
    args: [...streamIn, '--yolo'],
    differs: ['stdout', 'request'],
    stdin: '{"type":"user","message":{"role":"user","content":"read nb \\ud83d"}}\n',
    settings: {
      env: { SURROGATE_NOTE: 'cfg \ud83d' },
      ...hooks({
        PostToolUse: [sh(`printf '%s\\n' '{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"hook \\ud83d"}}'`)],
      }),
    },
    files: {
      'nb.ipynb': '{"cells":[{"cell_type":"markdown","id":"c1","source":["cell \\ud83d"]}],"metadata":{},"nbformat":4,"nbformat_minor":0}\n',
    },
    replies: [use(['Read', { file_path: '<ws>/nb.ipynb' }]), say('all read')],
    exit: 0,
    requests: 2,
    zigCheck: (zig) => {
      const errs: string[] = [];
      const req0 = JSON.stringify(zig.requests[0]?.body ?? {});
      if (!req0.includes('read nb \uFFFD')) errs.push(`request[0] missing U+FFFD user prompt: ${req0.slice(-300)}`);
      const req1 = JSON.stringify(zig.requests[1]?.body ?? {});
      if (!req1.includes('cell \uFFFD')) errs.push('request[1] missing notebook cell with U+FFFD');
      if (!req1.includes('hook \uFFFD')) errs.push('request[1] missing hook context with U+FFFD');
      const result = zig.stdout.find((f: any) => f.type === 'result');
      if (result?.result !== 'all read') errs.push(`unexpected result: ${JSON.stringify(result)}`);
      return errs;
    },
  },
  // ---- N6 invalid tool names
  ...(() => {
    const n64 = 'a'.repeat(64);
    const n65 = 'a'.repeat(65);
    const n200 = 'b'.repeat(200);
    const longPrefix = 'x'.repeat(80);
    return [
      {
        name: 'tool-name-chat',
        args: ['-p', 'hi'],
        files: { 'note.txt': 'ok\n' },
        replies: [
          use(
            ['functions.my tool', {}],
            ['a/b', {}],
            ['a b', {}],
            ['a.b', {}],
            ['工具', {}],
            ['tool🚀', {}],
            [n64, {}],
            [n65, {}],
            [n200, {}],
            [`${longPrefix}_1`, {}],
            [`${longPrefix}_2`, {}],
            [' ?', {}],
            ['! ', {}],
            ['Read', { file_path: '<ws>/note.txt' }],
          ),
          hello,
        ],
        exit: 0,
        requests: 2,
      },
      {
        name: 'tool-name-messages',
        args: ['-p', 'hi'],
        provider: claude,
        replies: [
          {
            body:
              messages.start() +
              messages.tool(0, 'toolu_1', 'functions.my tool', '{}') +
              messages.tool(1, 'toolu_2', 'a.b', '{}') +
              messages.tool(2, 'toolu_3', 'a b', '{}') +
              messages.tool(3, 'toolu_4', '工具🚀', '{}') +
              messages.tool(4, 'toolu_5', n65, '{}') +
              messages.end('tool_use'),
          },
          helloClaude,
        ],
        exit: 0,
        requests: 2,
      },
      {
        name: 'tool-name-responses',
        args: ['-p', 'hi'],
        provider: gpt,
        replies: [
          {
            body:
              responses.start() +
              responses.tool(0, 'call_1', 'functions.my tool', '{}') +
              responses.tool(1, 'call_2', 'a.b', '{}') +
              responses.tool(2, 'call_3', 'a b', '{}') +
              responses.tool(3, 'call_4', '工具🚀', '{}') +
              responses.tool(4, 'call_5', n65, '{}') +
              responses.end(),
          },
          helloResponses,
        ],
        exit: 0,
        requests: 2,
      },
      {
        name: 'tool-name-gemini',
        differs: [
          'stdout[1].message.content[0].id',
          'stdout[2].message.content[0].id',
          'stdout[3].message.content[0].id',
          'stdout[4].message.content[0].id',
          'stdout[5].message.content[0].id',
          'stdout[6].message.content[0].tool_use_id',
          'stdout[7].message.content[0].tool_use_id',
          'stdout[8].message.content[0].tool_use_id',
          'stdout[9].message.content[0].tool_use_id',
          'stdout[10].message.content[0].tool_use_id',
        ],
        args: ['-p', 'hi'],
        provider: google,
        replies: [
          {
            body: gemini.parts(
              [
                { functionCall: { name: 'functions.my tool', args: {} } },
                { functionCall: { name: 'a.b', args: {} } },
                { functionCall: { name: 'a b', args: {} } },
                { functionCall: { name: '工具🚀', args: {} } },
                { functionCall: { name: n65, args: {} } },
              ],
              'STOP',
            ),
          },
          helloGoogle,
        ],
        exit: 0,
        requests: 2,
      },
      {
        name: 'tool-name-resume',
        args: ['-p', 'first', '--session-id', sessionId],
        replies: [
          use(['functions.my tool', {}], ['a/b', {}], ['a b', {}]),
          say('turn1 ok'),
          say('turn2 ok'),
        ],
        then: [['-p', 'second', '--resume', sessionId]],
        exit: 0,
        requests: 3,
        zigCheck: (zig) => {
          const errs: string[] = [];
          const frameNames = zig.stdout
            .filter((f: any) => f.type === 'assistant')
            .flatMap((f: any) => f.message?.content ?? [])
            .filter((b: any) => b.type === 'tool_use')
            .map((b: any) => b.name);
          if (JSON.stringify(frameNames) !== JSON.stringify(['functions.my tool', 'a/b', 'a b'])) {
            errs.push(`unexpected frame tool_use names: ${JSON.stringify(frameNames)}`);
          }
          for (const idx of [1, 2]) {
            const sentNames = (zig.requests[idx]?.body?.messages ?? [])
              .filter((m: any) => m.role === 'assistant')
              .flatMap((m: any) => m.tool_calls ?? [])
              .map((tc: any) => tc.function?.name);
            if (JSON.stringify(sentNames) !== JSON.stringify(['functions_my_tool_vme3lz', 'a_b_00214k', 'a_b_0020rn'])) {
              errs.push(`request[${idx}] unexpected wire tool names: ${JSON.stringify(sentNames)}`);
            }
          }
          return errs;
        },
      },
      {
        name: 'tool-name-mcp-real',
        args: ['-p', 'hi', '--yolo', '--include-hook-events'],
        files: { 'note.txt': 'ok\n' },
        settings: {
          ...eager,
          mcpServers: { fake: fake('names=echo') },
          ...hooks({ PreToolUse: [sh('cat')], PostToolUse: [sh('cat')] }),
        },
        unordered: true,
        replies: [
          use(
            ['functions.my tool', {}],
            ['mcp__fake__echo', { text: 'kept' }],
            ['Read', { file_path: '<ws>/note.txt' }],
          ),
          hello,
        ],
        exit: 0,
        requests: 2,
      },
    ];
  })(),
  // ---- C3: resumed and compacted sessions use current AGENTS.md and rules
  {
    name: 'agents-md-resume-changed',
    args: ['-p', 'first', '--session-id', sessionId],
    setup: 'mkdir -p .git',
    files: {
      '~/.qoder/AGENTS.md': 'USER_OLD\n',
      '~/.qoder/rules/u.md': 'USER_RULE_OLD\n',
      'AGENTS.md': 'PROJ_OLD\n@docs/imp.md\n',
      'docs/imp.md': 'IMP_OLD\n',
      'AGENTS.local.md': 'LOCAL_OLD\n',
      '.qoder/rules/a.md': 'PROJ_RULE_OLD\n',
      '.qoder/rules/m.md': md('trigger: model_decision\ndescription: OLD_DESC', 'BODY_OLD'),
    },
    replies: [say('one'), say('two')],
    between: [
      `printf 'USER_NEW\\n' > "$HOME/.qoder/AGENTS.md" && ` +
        `printf 'USER_RULE_NEW\\n' > "$HOME/.qoder/rules/u.md" && ` +
        `printf 'PROJ_NEW\\n@docs/imp.md\\n' > AGENTS.md && ` +
        `printf 'IMP_NEW\\n' > docs/imp.md && ` +
        `printf 'LOCAL_NEW\\n' > AGENTS.local.md && ` +
        `printf 'PROJ_RULE_NEW\\n' > .qoder/rules/a.md && ` +
        `printf -- '---\\ntrigger: model_decision\\ndescription: NEW_DESC\\n---\\nBODY_NEW\\n' > .qoder/rules/m.md`,
    ],
    then: [['-p', 'second', '--resume', sessionId]],
    exit: 0,
    requests: 2,
  },
  {
    name: 'agents-md-resume-continue',
    args: ['-p', 'first', '--session-id', sessionId],
    setup: 'mkdir -p .git',
    files: {
      'AGENTS.md': 'ROOT\n@docs/imp.md\n',
      'docs/imp.md': 'IMPORT_V1\n',
    },
    replies: [say('one'), say('two')],
    between: [`printf 'IMPORT_V2\\n' > docs/imp.md`],
    then: [['-p', 'second', '--continue']],
    exit: 0,
    requests: 2,
  },
  {
    name: 'agents-md-resume-added',
    args: ['-p', 'first', '--session-id', sessionId],
    setup: 'mkdir -p .git',
    replies: [say('one'), say('two')],
    between: [
      `mkdir -p .qoder/rules "$HOME/.qoder/rules" docs && ` +
        `printf 'USER_ADDED\\n' > "$HOME/.qoder/AGENTS.md" && ` +
        `printf 'IMP_ADDED\\n' > docs/imp.md && ` +
        `printf 'PROJ_ADDED\\n@docs/imp.md\\n' > AGENTS.md && ` +
        `printf 'LOCAL_ADDED\\n' > AGENTS.local.md && ` +
        `printf 'RULE_ADDED\\n' > .qoder/rules/a.md && ` +
        `printf -- '---\\ntrigger: model_decision\\ndescription: ADDED_DESC\\n---\\nBODY\\n' > .qoder/rules/m.md`,
    ],
    then: [['-p', 'second', '--resume', sessionId]],
    exit: 0,
    requests: 2,
  },
  {
    name: 'agents-md-resume-deleted',
    args: ['-p', 'first', '--session-id', sessionId],
    setup: 'mkdir -p .git',
    files: {
      '~/.qoder/AGENTS.md': 'USER_GONE\n',
      'AGENTS.md': 'PROJ_GONE\n',
      'AGENTS.local.md': 'LOCAL_GONE\n',
      '.qoder/rules/a.md': 'RULE_GONE\n',
      '.qoder/rules/m.md': md('trigger: model_decision\ndescription: GONE_DESC', 'BODY'),
    },
    replies: [say('one'), say('two')],
    between: [`rm -f "$HOME/.qoder/AGENTS.md" AGENTS.md AGENTS.local.md .qoder/rules/a.md .qoder/rules/m.md`],
    then: [['-p', 'second', '--resume', sessionId]],
    exit: 0,
    requests: 2,
  },
  {
    name: 'agents-md-resume-emptied',
    args: ['-p', 'first', '--session-id', sessionId],
    setup: 'mkdir -p .git',
    files: { 'AGENTS.md': 'WAS_PRESENT\n' },
    replies: [say('one'), say('two')],
    between: [`printf '   \\n\\t\\n' > AGENTS.md`],
    then: [['-p', 'second', '--resume', sessionId]],
    exit: 0,
    requests: 2,
  },
  {
    name: 'agents-md-resume-unchanged',
    args: ['-p', 'first', '--session-id', sessionId],
    setup: 'mkdir -p .git',
    files: {
      '~/.qoder/AGENTS.md': 'STABLE_USER\n',
      'AGENTS.md': 'STABLE_PROJ\n',
      '.qoder/rules/a.md': 'STABLE_RULE\n',
      '.qoder/rules/m.md': md('trigger: model_decision\ndescription: STABLE_DESC', 'BODY'),
    },
    replies: [say('one'), say('two')],
    then: [['-p', 'second', '--resume', sessionId]],
    exit: 0,
    requests: 2,
    zigCheck: (zig) => {
      const m0 = JSON.stringify(zig.requests[0]?.body?.messages?.[1]);
      const m1 = JSON.stringify(zig.requests[1]?.body?.messages?.[1]);
      return m0 === m1 ? [] : ['first user message changed across unchanged resume (breaks prompt caching)'];
    },
  },
  {
    name: 'agents-md-resume-fork-and-cwd',
    args: ['-p', 'first', '-w', 'sub', '--session-id', sessionId],
    setup: 'mkdir -p .git sub',
    files: { 'AGENTS.md': 'ROOT_V1\n', 'sub/AGENTS.md': 'SUB_V1\n' },
    replies: [say('one'), say('two'), say('three')],
    between: [
      `printf 'ROOT_V2\\n' > AGENTS.md && printf 'SUB_V2\\n' > sub/AGENTS.md`,
      `printf 'ROOT_V3\\n' > AGENTS.md && printf 'SUB_V3\\n' > sub/AGENTS.md`,
    ],
    then: [
      ['-p', 'forked', '-w', 'sub', '--resume', sessionId, '--fork-session', '--session-id', otherId],
      ['-p', 'orig', '-w', 'sub', '--resume', sessionId],
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'agents-md-resume-subdir-jit',
    args: ['-p', 'first', '--session-id', sessionId],
    setup: 'mkdir -p .git',
    files: {
      'AGENTS.md': 'ROOT_V1\n',
      'sub/AGENTS.md': 'SUB_99\n',
      'sub/file.txt': 'one\n',
      'sub/other.txt': 'two\n',
    },
    replies: [
      use(['Read', { file_path: '<ws>/sub/file.txt' }]),
      say('one'),
      use(['Read', { file_path: '<ws>/sub/other.txt' }]),
      say('two'),
    ],
    between: [`printf 'ROOT_V2\\n' > AGENTS.md`],
    then: [['-p', 'second', '--resume', sessionId]],
    exit: 0,
    requests: 4,
  },
  {
    name: 'agents-md-resume-legacy-transcript',
    args: ['-p', 'first', '--session-id', sessionId],
    setup: 'mkdir -p .git',
    files: { 'AGENTS.md': 'INITIAL_AGENTS\n' },
    replies: [say('one'), say('two'), say('three')],
    between: [
      `printf 'CURRENT_AGENTS\\n' > AGENTS.md && python3 - << 'PY'\n` +
        `import json, os, re, pathlib\n` +
        `cwd = os.getcwd()\n` +
        `enc = re.sub(r'[^A-Za-z0-9]', '-', cwd)\n` +
        `p = pathlib.Path(os.environ['HOME']) / '.qoder' / 'projects' / enc / '${sessionId}.jsonl'\n` +
        // Only zoder wrote sessions like this, so QC (BRAND_NAME) keeps its own.
        `if p.exists() and 'BRAND_NAME' not in os.environ:\n` +
        `    lines = p.read_text().splitlines()\n` +
        `    old_i = {'type': 'text', 'text': '<system-reminder>\\nCodebase and user instructions are shown below. Be sure to adhere to these instructions. IMPORTANT: These instructions OVERRIDE any default behavior and you MUST follow them exactly as written.\\n\\nContents of ' + cwd + '/AGENTS.md (project instructions, checked into the codebase):\\n\\nLEGACY_STALE\\n</system-reminder>\\n'}\n` +
        `    old_m = {'type': 'text', 'text': "<system-reminder>\\nAs you answer the user's questions, you can use the following context:\\n# modelDecisionRules\\n- /old: stale\\n</system-reminder>\\n\\n"}\n` +
        `    out = []\n` +
        `    injected = False\n` +
        `    for l in lines:\n` +
        `        o = json.loads(l)\n` +
        `        if not injected and o.get('type') == 'user' and isinstance(o.get('message', {}).get('content'), list):\n` +
        `            c = o['message']['content']\n` +
        `            idx = next((i for i, b in enumerate(c) if isinstance(b, dict) and str(b.get('text', '')).startswith("<system-reminder>\\nToday's date is ")), len(c) - 1)\n` +
        `            c[idx:idx] = [old_i, old_m]\n` +
        `            injected = True\n` +
        `        out.append(json.dumps(o))\n` +
        `    p.write_text('\\n'.join(out) + '\\n')\n` +
        `PY`,
      // Verify resuming did not rewrite the old entry on disk.
      `python3 - << 'PY'\n` +
        `import os, re, pathlib, sys\n` +
        `cwd = os.getcwd()\n` +
        `enc = re.sub(r'[^A-Za-z0-9]', '-', cwd)\n` +
        `p = pathlib.Path(os.environ['HOME']) / '.qoder' / 'projects' / enc / '${sessionId}.jsonl'\n` +
        `if p.exists() and 'BRAND_NAME' not in os.environ and 'LEGACY_STALE' not in p.read_text():\n` +
        `    sys.exit('old transcript entry was rewritten')\n` +
        `PY`,
    ],
    then: [
      ['-p', 'second', '--resume', sessionId],
      ['-p', 'third', '--resume', sessionId],
    ],
    exit: 0,
    requests: 3,
    zigCheck: (zig) => {
      const errs: string[] = [];
      for (const idx of [1, 2]) {
        const raw = JSON.stringify(zig.requests[idx]?.body?.messages?.[1]);
        if (!raw.includes('CURRENT_AGENTS')) errs.push(`req[${idx}] missing CURRENT_AGENTS on legacy resume`);
        if (raw.includes('LEGACY_STALE')) errs.push(`req[${idx}] stale LEGACY_STALE leaked on legacy resume`);
        if (raw.includes('modelDecisionRules')) errs.push(`req[${idx}] stale modelDecisionRules leaked on legacy resume`);
      }
      return errs;
    },
  },
  {
    name: 'agents-md-auto-compact-refresh',
    unordered: true,
    differs: counts(5),
    args: ['-p', 'hi', '--yolo'],
    provider: small,
    setup: 'mkdir -p .git',
    settings: hooks({
      PreCompact: [sh(`printf 'AFTER_AUTO_COMPACT\\n' > AGENTS.md && printf 'RULE_AFTER\\n' > .qoder/rules/a.md`)],
    }),
    files: {
      'AGENTS.md': 'BEFORE_AUTO_COMPACT\n',
      '.qoder/rules/a.md': 'RULE_BEFORE\n',
      b1: 'one\n',
      b2: 'two\n',
      b3: 'three\n',
    },
    replies: [
      use(['Read', { file_path: '<ws>/b1' }]),
      sized(use(['Read', { file_path: '<ws>/b2' }]), 45_000),
      say('<summary>SUM</summary>'),
      use(['Read', { file_path: '<ws>/b3' }]),
      say('fin'),
    ],
    exit: 0,
    requests: 5,
  },
  {
    name: 'agents-md-overflow-compact-refresh',
    unordered: true,
    differs: counts(5),
    args: ['-p', 'hi', '--yolo'],
    setup: 'mkdir -p .git',
    settings: hooks({
      PreCompact: [sh(`printf 'AFTER_OVERFLOW_COMPACT\\n' > AGENTS.md`)],
    }),
    files: {
      'AGENTS.md': 'BEFORE_OVERFLOW_COMPACT\n',
      b1: 'one is long\n'.repeat(900),
      b2: 'two\n',
    },
    replies: [
      use(['Read', { file_path: '<ws>/b1' }]),
      sized(use(['Read', { file_path: '<ws>/b2' }]), 15_000),
      tooLong,
      say('<summary>SUM</summary>'),
      say('fin'),
    ],
    exit: 0,
    requests: 5,
  },
  {
    name: 'agents-md-manual-compact-refresh',
    differs: [...counts(6), 'stdout[9].usage.input_tokens', 'stdout[9].usage.output_tokens'],
    args: [...streamIn, '--yolo'],
    setup: 'mkdir -p .git',
    settings: hooks({
      PreCompact: [sh(`printf 'AFTER_MANUAL_COMPACT\\n' > AGENTS.md`)],
    }),
    files: { 'AGENTS.md': 'BEFORE_MANUAL_COMPACT\n' },
    stdin: user('first ' + 'long '.repeat(400)) + user('/compact') + user('second'),
    replies: [sized(say('one'), 5_000), say('<summary>S</summary>'), say('two')],
    exit: 0,
    requests: 3,
  },
  {
    name: 'agents-md-manual-compact-resume',
    differs: [...counts(6), 'stdout[9].usage.input_tokens', 'stdout[9].usage.output_tokens'],
    args: ['-p', 'first ' + 'long '.repeat(400), '--session-id', sessionId],
    setup: 'mkdir -p .git',
    files: { 'AGENTS.md': 'MANUAL_V1\n' },
    replies: [say('one'), say('<summary>S</summary>'), say('two')],
    between: [
      `printf 'MANUAL_V2\\n' > AGENTS.md`,
      `printf 'MANUAL_V3\\n' > AGENTS.md`,
    ],
    then: [
      ['-p', '/compact', '--resume', sessionId],
      ['-p', 'second', '--resume', sessionId],
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'agents-md-resume-subagent',
    args: ['-p', 'first', '--session-id', sessionId, '--yolo'],
    setup: 'mkdir -p .git',
    files: { 'AGENTS.md': 'SUBAGENT_V1\n' },
    replies: [
      say('one'),
      use(agent('check')),
      say('done'),
    ],
    agents: { check: [say('sub ok')] },
    between: [`printf 'SUBAGENT_V2\\n' > AGENTS.md`],
    then: [['-p', 'second', '--resume', sessionId, '--yolo']],
    exit: 0,
    requests: 4,
  },

  // ---- C4: AGENTS.md and AGENTS.local.md in added directories --------------
  {
    name: 'agents-md-add-dir',
    args: ['-p', 'hi', '--add-dir', '../extra'],
    setup:
      'mkdir -p .git .qoder/rules ../extra/.qoder/rules && ' +
      'printf "MAIN_AGENTS\\n" > AGENTS.md && ' +
      'printf "MAIN_LOCAL\\n" > AGENTS.local.md && ' +
      'printf "MAIN_RULE\\n" > .qoder/rules/m.md && ' +
      'printf "EXTRA_AGENTS\\n@./imp.md\\n" > ../extra/AGENTS.md && ' +
      'printf "EXTRA_IMP\\n" > ../extra/imp.md && ' +
      'printf "EXTRA_LOCAL\\n" > ../extra/AGENTS.local.md && ' +
      'printf "EXTRA_RULE\\n" > ../extra/.qoder/rules/e.md && ' +
      'printf -- "---\\ntrigger: model_decision\\ndescription: extra md\\n---\\nbody\\n" > ../extra/.qoder/rules/md.md',
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'agents-md-add-dir-jit-dedup',
    args: ['-p', 'hi', '--add-dir', '../extra'],
    setup:
      'mkdir -p .git ../extra/.qoder/rules ../extra/sub && ' +
      'printf "EXTRA_ROOT\\n" > ../extra/AGENTS.md && ' +
      'printf "EXTRA_LOCAL\\n" > ../extra/AGENTS.local.md && ' +
      'printf "EXTRA_ALWAYS\\n" > ../extra/.qoder/rules/always.md && ' +
      'printf -- "---\\npaths: [\\"sub/**\\"]\\n---\\nEXTRA_COND\\n" > ../extra/.qoder/rules/cond.md && ' +
      'printf "EXTRA_SUB\\n" > ../extra/sub/AGENTS.md && ' +
      'printf "hello\\n" > ../extra/sub/file.txt',
    replies: [use(['Read', { file_path: '<ws>/../extra/sub/file.txt' }]), hello],
    exit: 0,
    requests: 2,
  },
  {
    name: 'agents-md-add-dir-parent-git',
    args: ['-p', 'hi', '--add-dir', '../repo2/sub'],
    setup:
      'mkdir -p .git ../repo2/.git ../repo2/sub ../repo2/.qoder/rules && ' +
      'printf "ABOVE_GIT\\n" > ../AGENTS.md && ' +
      'printf "REPO2_ROOT\\n" > ../repo2/AGENTS.md && ' +
      'printf "REPO2_ROOT_LOCAL\\n" > ../repo2/AGENTS.local.md && ' +
      'printf "REPO2_RULE\\n" > ../repo2/.qoder/rules/r2.md && ' +
      'printf "REPO2_SUB\\n" > ../repo2/sub/AGENTS.md && ' +
      'printf "REPO2_SUB_LOCAL\\n" > ../repo2/sub/AGENTS.local.md',
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'agents-md-add-dir-settings',
    args: ['-p', 'hi'],
    settings: { permissions: { additionalDirectories: ['../user-extra'] } },
    setup:
      'mkdir -p .git .qoder ../user-extra ../proj-extra && ' +
      'printf "USER_EXTRA\\n" > ../user-extra/AGENTS.md && ' +
      'printf "PROJ_EXTRA\\n" > ../proj-extra/AGENTS.md && ' +
      'printf \'{"permissions":{"additionalDirectories":["../proj-extra"]}}\' > .qoder/settings.json',
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'agents-md-add-dir-sources-off',
    args: ['-p', 'hi', '--add-dir', '../extra', '--setting-sources', 'user'],
    files: { '~/.qoder/AGENTS.md': 'USER_AGENTS\n' },
    setup:
      'mkdir -p .git ../extra && ' +
      'printf "WS_AGENTS\\n" > AGENTS.md && ' +
      'printf "EXTRA_AGENTS\\n" > ../extra/AGENTS.md',
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'agents-md-add-dir-edge-cases',
    differs: ['stderr'],
    args: [
      '-p', 'hi',
      '--add-dir', 'child',
      '--add-dir', '..',
      '--add-dir', '../link-extra',
      '--add-dir', '../real-extra',
      '--add-dir', '.',
      '--add-dir', '../does-not-exist',
    ],
    setup:
      'mkdir -p .git child ../real-extra && ' +
      'printf "PARENT_AGENTS\\n" > ../AGENTS.md && ' +
      'printf "WS_AGENTS\\n" > AGENTS.md && ' +
      'printf "CHILD_AGENTS\\n" > child/AGENTS.md && ' +
      'printf "REAL_EXTRA\\n" > ../real-extra/AGENTS.md && ' +
      'ln -s ../real-extra ../link-extra',
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'agents-md-add-dir-budget',
    args: ['-p', 'hi', '-w', 'a/b', '--add-dir', '../../../e'],
    setup:
      'mkdir -p .git a/b ../e && ' +
      'python3 -c \'open("../e/AGENTS.md","w").write("e"*20480); open("a/b/AGENTS.md","w").write("w"*20480)\'',
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'agents-md-add-dir-symlink-escape',
    differs: ['request'],
    args: ['-p', 'hi', '--add-dir', '../extra'],
    setup:
      'mkdir -p .git ../outside ../extra/sub && ' +
      'printf "OUTSIDE_SECRET\\n" > ../outside/secret.md && ' +
      'ln -s ../outside/secret.md ../extra/AGENTS.md && ' +
      'ln -s ../../outside/secret.md ../extra/sub/AGENTS.md && ' +
      'printf "hello\\n" > ../extra/sub/file.txt',
    replies: [use(['Read', { file_path: '<ws>/../extra/sub/file.txt' }]), hello],
    zigCheck: (zig) => {
      const raw = JSON.stringify(zig.requests);
      return raw.includes('OUTSIDE_SECRET') ? ['symlinked AGENTS.md leaked OUTSIDE_SECRET'] : [];
    },
    exit: 0,
    requests: 2,
  },
  // ---- CronCreate / CronDelete / CronList / ScheduleWakeup
  {
    name: 'cron-stream-basic',
    args: streamIn,
    stdin: user('schedule things'),
    replies: [
      use(['CronList', {}]),
      use(['CronCreate', { cron: '*/5 * * * *', prompt: 'check status' }]),
      use(['CronCreate', { cron: '30 14 28 2 *', prompt: 'one time', recurring: false }]),
      use(['CronCreate', { cron: '0 9 * * 1-5', prompt: 'daily standup', recurring: true, permanent: true }]),
      use(['CronCreate', { cron: '0 9 1,15 * *', prompt: 'biweekly', expiresDays: 30, maxTurns: 3 }]),
      use(['CronList', {}]),
      use(['CronDelete', { id: 'missing1' }]),
      use(['ScheduleWakeup', { delaySeconds: 10, reason: 'short poll', prompt: 'check again', maxTurns: 2 }]),
      use(['ScheduleWakeup', { delaySeconds: 7200, reason: 'long poll', prompt: 'check later' }]),
      use(['ScheduleWakeup', { delaySeconds: 120, reason: 'normal poll', prompt: 'check soon' }]),
      use(['ScheduleWakeup', { stop: true }]),
      use(['ScheduleWakeup', { stop: true }]),
      say('done'),
    ],
    exit: 0,
    requests: 13,
  },
  {
    name: 'cron-validation-errors',
    args: streamIn,
    stdin: user('bad args'),
    replies: [
      use(['CronCreate', { cron: '', prompt: 'x' }]),
      use(['CronCreate', { cron: '* * * * *', prompt: '   ' }]),
      use(['CronCreate', { cron: 'not-a-cron', prompt: 'x' }]),
      use(['CronCreate', { cron: '0 0 30 2 *', prompt: 'feb 30' }]),
      use(['CronCreate', { cron: '* * * * *', prompt: 'x', permanent: true }]),
      use(['CronCreate', { cron: '* * * * *', prompt: 'x', recurring: false, expiresDays: 5 }]),
      use(['CronCreate', { cron: '* * * * *', prompt: 'x', expiresDays: 0 }]),
      use(['CronCreate', { cron: '* * * * *', prompt: 'x', maxTurns: 0 }]),
      use(['CronDelete', { id: '   ' }]),
      use(['ScheduleWakeup', { reason: 'r', prompt: 'p' }]),
      use(['ScheduleWakeup', { delaySeconds: 60, reason: '', prompt: 'p' }]),
      use(['ScheduleWakeup', { delaySeconds: 60, reason: 'r', prompt: '  ' }]),
      say('all rejected'),
    ],
    exit: 0,
    requests: 13,
  },
  {
    name: 'cron-plain-print-refused',
    differs: ['stdout', 'request'],
    args: ['-p', 'try scheduling in plain -p'],
    replies: [
      use(['CronCreate', { cron: '*/5 * * * *', prompt: 'ping' }]),
      use(['ScheduleWakeup', { delaySeconds: 60, reason: 'wait', prompt: 'ping' }]),
      use(['CronList', {}]),
      use(['ScheduleWakeup', { stop: true }]),
      say('noted'),
    ],
    zigCheck: (zig) => {
      const errs: string[] = [];
      const results = zig.stdout
        .filter((f: any) => f.type === 'user')
        .flatMap((f: any) => f.message?.content ?? []);
      if (results.length !== 4) return [`expected 4 tool results, got ${results.length}`];
      if (!results[0].is_error || !String(results[0].content).includes('plain -p mode')) {
        errs.push(`expected plain -p error for CronCreate, got ${JSON.stringify(results[0])}`);
      }
      if (!results[1].is_error || !String(results[1].content).includes('plain -p mode')) {
        errs.push(`expected plain -p error for ScheduleWakeup, got ${JSON.stringify(results[1])}`);
      }
      if (results[2].is_error || results[2].content !== 'No scheduled jobs.') {
        errs.push(`expected empty CronList, got ${JSON.stringify(results[2])}`);
      }
      if (results[3].is_error || !String(results[3].content).includes('no pending wakeup')) {
        errs.push(`expected stop ok, got ${JSON.stringify(results[3])}`);
      }
      return errs;
    },
    exit: 0,
    requests: 5,
  },
  {
    name: 'cron-durable-and-max-credits-refused',
    differs: ['stdout', 'request'],
    args: streamIn,
    stdin: user('try unsupported limits'),
    replies: [
      use(['CronCreate', { cron: '*/5 * * * *', prompt: 'persist', durable: true }]),
      use(['CronCreate', { cron: '*/5 * * * *', prompt: 'capped', maxCredits: 10 }]),
      use(['ScheduleWakeup', { delaySeconds: 60, reason: 'wait', prompt: 'capped', maxCredits: 5 }]),
      use(['CronList', {}]),
      say('done'),
    ],
    zigCheck: (zig) => {
      const errs: string[] = [];
      const results = zig.stdout
        .filter((f: any) => f.type === 'user')
        .flatMap((f: any) => f.message?.content ?? []);
      if (results.length !== 4) return [`expected 4 tool results, got ${results.length}`];
      if (!results[0].is_error || !String(results[0].content).includes('durable: true is not supported')) {
        errs.push(`expected durable error, got ${JSON.stringify(results[0])}`);
      }
      if (!results[1].is_error || !String(results[1].content).includes('maxCredits is not supported')) {
        errs.push(`expected CronCreate maxCredits error, got ${JSON.stringify(results[1])}`);
      }
      if (!results[2].is_error || !String(results[2].content).includes('maxCredits is not supported')) {
        errs.push(`expected ScheduleWakeup maxCredits error, got ${JSON.stringify(results[2])}`);
      }
      if (results[3].is_error || results[3].content !== 'No scheduled jobs.') {
        errs.push(`expected empty CronList, got ${JSON.stringify(results[3])}`);
      }
      return errs;
    },
    exit: 0,
    requests: 5,
  },
  {
    name: 'cron-permissions-and-exclude',
    args: [...streamIn, '--disallowed-tools', 'CronList'],
    stdin: user('check rules'),
    settings: {
      permissions: { deny: ['CronCreate'], ask: ['CronDelete'] },
      tools: { exclude: ['ScheduleWakeupTool'] },
    },
    replies: [
      use(['CronCreate', { cron: '*/5 * * * *', prompt: 'x' }]),
      use(['CronDelete', { id: 'abc12345' }]),
      use(['CronList', {}]),
      use(['ScheduleWakeup', { delaySeconds: 60, reason: 'r', prompt: 'p' }]),
      say('done'),
    ],
    exit: 0,
    requests: 5,
  },
  {
    name: 'cron-tools-flag-excluded',
    args: ['-p', 'hi', '--tools', 'Read'],
    omitted: [' - Prefer dedicated tools over Bash', ' - Use TaskCreate, TaskGet, TaskUpdate, and TaskList', ' - Use the Agent tool', ' - For broad codebase exploration', ' - When the user types `/<skill-name>`'],
    replies: [hello],
    zigCheck: (zig) => {
      const tools = zig.requests[0]?.body?.shared_tools ?? [];
      return JSON.stringify(tools) === JSON.stringify(['Read']) ? [] : [`expected only Read, got ${JSON.stringify(tools)}`];
    },
    exit: 0,
    requests: 1,
  },
  {
    name: 'cron-hooks',
    args: [...streamIn, '--include-hook-events'],
    stdin: user('hooked'),
    unordered: true,
    differs: ['stderr'],
    settings: hooks({
      PreToolUse: [sh('python3 -c "import sys,json; d=json.load(sys.stdin); print(json.dumps({\'hookSpecificOutput\':{\'hookEventName\':\'PreToolUse\',\'permissionDecision\':\'deny\',\'permissionDecisionReason\':\'cron blocked\'}})) if d.get(\'tool_name\')==\'CronCreate\' else print(\'{}\')"')],
      PostToolUse: [sh('python3 -c "import sys,json; d=json.load(sys.stdin); print(\'saw:\' + d.get(\'tool_name\', \'\'))"')],
    }),
    replies: [
      use(['CronCreate', { cron: '*/5 * * * *', prompt: 'blocked' }]),
      use(['ScheduleWakeup', { stop: true }]),
      say('done'),
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'cron-subagents',
    unordered: true,
    args: streamIn,
    stdin: user('delegate'),
    replies: [
      use(
        agent('explore-check', { subagent_type: 'Explore' }),
        agent('plan-check', { subagent_type: 'Plan' }),
        agent('gp-fg-check', { subagent_type: 'general-purpose' }),
        later('gp-bg-check', { subagent_type: 'general-purpose' }),
      ),
      say('waiting'),
      say('all done'),
    ],
    agents: {
      'explore-check': [say('explored')],
      'plan-check': [say('planned')],
      'gp-fg-check': [say('fg done')],
      'gp-bg-check': [{ ...say('bg done'), delay: 1500 }], // after 'waiting'
    },
    exit: 0,
  },
  {
    name: 'cron-plan-mode',
    differs: ['stdout', 'request'],
    args: [...streamIn, '--permission-mode', 'plan'],
    stdin: user('plan and schedule'),
    replies: [
      use(['CronCreate', { cron: '*/5 * * * *', prompt: 'check plan' }]),
      use(['CronList', {}]),
      use(['ScheduleWakeup', { delaySeconds: 60, reason: 'wait', prompt: 'recheck' }]),
      use(['ScheduleWakeup', { stop: true }]),
      say('planned'),
    ],
    zigCheck: (zig) => {
      const errs: string[] = [];
      const init = zig.stdout.find((f: any) => f.type === 'system' && f.subtype === 'init');
      if (!init || init.permissionMode !== 'plan') errs.push(`expected init permissionMode=plan, got ${JSON.stringify(init?.permissionMode)}`);
      const results = zig.stdout.filter((f: any) => f.type === 'user').flatMap((f: any) => f.message?.content ?? []);
      if (results.length !== 4) return [`expected 4 tool results, got ${results.length}`];
      for (const [i, r] of results.entries()) {
        if (r.is_error) errs.push(`expected cron tool #${i} allowed in plan mode, got error: ${JSON.stringify(r)}`);
      }
      return errs;
    },
    exit: 0,
    requests: 5,
  },
  {
    name: 'cron-loop-stream',
    args: streamIn,
    stdin: [
      user('/loop 5m check build'),
      user('/loop watch CI --max-turns 2'),
      user('/loop'),
    ].join(''),
    replies: [
      use(['CronCreate', { cron: '*/5 * * * *', prompt: 'check build', recurring: true }]),
      say('scheduled fixed'),
      use(['ScheduleWakeup', { delaySeconds: 120, reason: 'check CI', prompt: 'watch CI', maxTurns: 2 }]),
      say('scheduled dynamic'),
      say('showed usage'),
    ],
    zigCheck: (zig) => {
      const errs: string[] = [];
      const req0 = JSON.stringify(zig.requests[0]?.body?.messages ?? []);
      if (!req0.includes('The interval is: `5m`')) errs.push('missing fixed-interval /loop prompt in req 0');
      const req2 = JSON.stringify(zig.requests[2]?.body?.messages ?? []);
      if (!req2.includes('dynamic-pacing mode') || !req2.includes('`maxTurns`: `2`')) errs.push('missing dynamic /loop prompt with maxTurns in req 2');
      const req4 = JSON.stringify(zig.requests[4]?.body?.messages ?? []);
      if (!req4.includes('Usage: /loop [interval] <prompt>')) errs.push('missing /loop usage message in req 4');
      return errs;
    },
    exit: 0,
    requests: 5,
  },
  {
    name: 'cron-loop-multiline-skill',
    args: streamIn,
    stdin: user('invoke multiline loops'),
    replies: [
      use(['Skill', { skill: 'loop', args: 'Check these:\n- CI status\n- open PRs' }]),
      use(['Skill', { skill: 'loop', args: 'Check:\n- deploy\n- logs every 10m' }]),
      say('done'),
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'cron-loop-plain-print-refused',
    differs: ['exit', 'opening', 'stdout', 'request'],
    args: ['-p', '/loop 5m check build'],
    replies: [hello],
    zigCheck: (zig) => {
      const errs: string[] = [];
      if (zig.exit !== 1) errs.push(`expected exit 1, got ${zig.exit}`);
      if (zig.requests.length !== 0) errs.push(`expected 0 model requests, got ${zig.requests.length}`);
      const res = zig.stdout.find((f: any) => f.type === 'result');
      const errors = Array.isArray(res?.errors) ? res.errors.join(' ') : String(res?.result ?? '');
      if (!res || !res.is_error || !errors.includes('plain -p mode')) {
        errs.push(`expected plain -p refusal in result frame, got ${JSON.stringify(res)}`);
      }
      return errs;
    },
    exit: 0,
    zigExit: 1,
    requests: 1,
  },
  {
    name: 'cron-loop-skill-plain-print-refused',
    differs: ['stdout', 'request'],
    args: ['-p', 'try calling loop skill'],
    replies: [
      use(['Skill', { skill: 'loop', args: '5m check build' }]),
      say('noted'),
    ],
    zigCheck: (zig) => {
      const errs: string[] = [];
      const results = zig.stdout.filter((f: any) => f.type === 'user').flatMap((f: any) => f.message?.content ?? []);
      if (results.length !== 1) return [`expected 1 tool result, got ${results.length}`];
      if (!results[0].is_error || !String(results[0].content).includes('plain -p mode')) {
        errs.push(`expected plain -p refusal from Skill(loop), got ${JSON.stringify(results[0])}`);
      }
      return errs;
    },
    exit: 0,
    requests: 2,
  },
  {
    name: 'cron-loop-unsupported-flags',
    differs: ['stdout', 'request'],
    args: streamIn,
    stdin: user('try unsupported loop flags'),
    replies: [
      use(['Skill', { skill: 'loop', args: '--durable 5m check' }]),
      use(['Skill', { skill: 'loop', args: '--max-credits 10 monitor CI' }]),
      say('done'),
    ],
    zigCheck: (zig) => {
      const errs: string[] = [];
      const results = zig.stdout.filter((f: any) => f.type === 'user').flatMap((f: any) => f.message?.content ?? []);
      if (results.length !== 2) return [`expected 2 tool results, got ${results.length}`];
      if (!results[0].is_error || !String(results[0].content).includes('--durable')) {
        errs.push(`expected --durable refusal, got ${JSON.stringify(results[0])}`);
      }
      if (!results[1].is_error || !String(results[1].content).includes('--max-credits')) {
        errs.push(`expected --max-credits refusal, got ${JSON.stringify(results[1])}`);
      }
      return errs;
    },
    exit: 0,
    requests: 3,
  },
  {
    name: 'cron-worktree-loop-md',
    args: [...streamIn, '--yolo'],
    setup:
      'git init -q . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init',
    stdin: user('enter worktree and run loop'),
    replies: [
      use(['EnterWorktree', { name: 'loop-wt' }]),
      use(['Write', { file_path: '.qoder/loop.md', content: '- worktree loop item\n' }]),
      use(['Skill', { skill: 'loop', args: '' }]),
      use(['ExitWorktree', { action: 'keep' }]),
      use(['Skill', { skill: 'loop', args: '' }]),
      say('done'),
    ],
    zigCheck: (zig) => {
      const errs: string[] = [];
      const req3 = JSON.stringify(zig.requests[3]?.body?.messages ?? []);
      if (!req3.includes('<<loop.md-dynamic>>')) {
        errs.push('expected /loop inside worktree to detect worktree .qoder/loop.md');
      }
      const req5 = JSON.stringify(zig.requests[5]?.body?.messages ?? []);
      if (!req5.includes('Usage: /loop [interval] <prompt>')) {
        errs.push('expected /loop after ExitWorktree to fall back to usage when main checkout has no loop.md');
      }
      return errs;
    },
    exit: 0,
    requests: 6,
  },
  // ---- Monitor tool
  {
    name: 'monitor-events-exit',
    unordered: true,
    args: ['-p', 'hi', '--yolo'],
    replies: [
      use(['Monitor', { description: 'watch build', command: 'echo step-one; sleep 0.5; echo step-two', timeout_ms: 5000 }]),
      hello,
      say('got first'),
      say('all done'),
    ],
    exit: 0,
    requests: 4,
  },
  {
    name: 'monitor-exit-quiet-and-fail',
    unordered: true,
    args: ['-p', 'hi', '--yolo'],
    replies: [
      use(['Monitor', { description: 'quiet watch', command: 'sleep 0.3', timeout_ms: 5000 }]),
      hello,
      use(['Monitor', { description: 'failing watch', command: 'sleep 0.3; exit 3', timeout_ms: 5000 }]),
      say('waiting fail'),
      say('saw fail'),
    ],
    exit: 0,
    requests: 5,
  },
  {
    name: 'monitor-timeout-stderr',
    unordered: true,
    args: ['-p', 'hi', '--yolo'],
    replies: [
      use(['Monitor', { description: 'stderr watch', command: 'echo bad-err >&2; sleep 10', timeout_ms: 1000 }]),
      hello,
      say('saw expiry'),
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'monitor-task-stop',
    unordered: true,
    args: ['-p', 'hi', '--yolo'],
    replies: [
      use(['Monitor', { description: 'long watch', command: 'echo ready; sleep 10', timeout_ms: 60000 }]),
      use(['Bash', { command: 'sleep 0.5', description: 'Wait' }]),
      use(['TaskStop', { task_id: '<last_task_id>' }]),
      use(['TaskStop', { task_id: '<last_task_id>' }]),
      hello,
    ],
    exit: 0,
    requests: 5,
  },
  {
    name: 'monitor-validation',
    args: ['-p', 'hi', '--yolo'],
    replies: [
      use(
        ['Monitor', { command: 'echo hi' }],
        ['Monitor', { description: 'missing cmd' }],
        ['Monitor', { description: 'too small', command: 'echo hi', timeout_ms: 500 }],
        ['Monitor', { description: 'too large', command: 'echo hi', timeout_ms: 4000000 }],
        ['Monitor', { description: 'ctrl', command: 'echo \u0007' }],
      ),
      hello,
    ],
    exit: 0,
    requests: 2,
  },
  {
    name: 'monitor-ws-refused',
    differs: ['stdout', 'request'],
    args: ['-p', 'hi', '--yolo'],
    replies: [
      use(['Monitor', { description: 'socket watch', ws: { url: 'wss://example.com/events' }, timeout_ms: 5000 }]),
      hello,
    ],
    zigCheck: (zig) => {
      const raw = JSON.stringify(zig.requests);
      return raw.includes('WebSocket monitor source (ws) is not supported') ? [] : ['expected explicit ws refusal error'];
    },
    exit: 0,
    requests: 2,
  },
  {
    name: 'monitor-permissions',
    unordered: true,
    args: ['-p', 'hi', '--allowed-tools', 'Monitor(echo *),Monitor(sleep *)', '--disallowed-tools', 'Monitor(echo secret*)'],
    files: { '.env': 'SECRET=1\n' },
    settings: { permissions: { deny: ['Read(.env)'] } },
    replies: [
      use(
        ['Monitor', { description: 'denied rule', command: 'echo secret-val', timeout_ms: 5000 }],
        ['Monitor', { description: 'denied read', command: 'cat .env', timeout_ms: 5000 }],
        ['Monitor', { description: 'unapproved mutating', command: 'touch nope', timeout_ms: 5000 }],
        ['Monitor', { description: 'allowed echo', command: 'sleep 0.3; echo allowed-ok', timeout_ms: 5000 }],
      ),
      hello,
      say('done'),
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'monitor-plan-mode',
    unordered: true,
    differs: ['stdout', 'request'],
    args: ['-p', 'hi', '--permission-mode', 'plan', '--allowed-tools', 'Monitor'],
    replies: [
      use(['Monitor', { description: 'mutating in plan', command: 'touch should-not-exist', timeout_ms: 5000 }]),
      use(['Monitor', { description: 'readonly in plan', command: 'sleep 0.3; echo plan-ok', timeout_ms: 5000 }]),
      hello,
      say('plan done'),
    ],
    zigCheck: (zig) => {
      const raw = JSON.stringify(zig.requests);
      const errs: string[] = [];
      if (!raw.includes('Plan mode is active: only read-only shell commands are allowed.')) errs.push('expected plan mode denial for mutating Monitor');
      if (!raw.includes('plan-ok')) errs.push('expected read-only Monitor event in plan mode');
      return errs;
    },
    exit: 0,
    requests: 4,
  },
  {
    name: 'monitor-excluded-and-sleep',
    args: ['-p', 'hi', '--yolo', '--disallowed-tools', 'Monitor'],
    replies: [
      use(['Monitor', { description: 'blocked', command: 'echo hi', timeout_ms: 5000 }]),
      use(['Bash', { command: 'sleep 30' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const firstTools = (zig.requests[0]?.body?.tools ?? []).map((t: any) => t.function?.name);
      const errs: string[] = [];
      if (firstTools.includes('Monitor')) errs.push('Monitor must not be declared when excluded');
      const thirdReq = JSON.stringify(zig.requests[2] ?? {});
      if (thirdReq.includes('use Monitor with an until-loop')) errs.push('blocked sleep must omit Monitor hint when Monitor is excluded');
      return errs;
    },
    exit: 0,
    requests: 3,
  },
  {
    name: 'monitor-stream-json',
    unordered: true,
    args: [...streamIn, '--yolo'],
    stdin: user('start watch'),
    replies: [
      use(['Monitor', { description: 'stream watch', command: 'sleep 0.4; echo ping', timeout_ms: 5000 }]),
      hello,
      say('saw ping'),
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'monitor-print-ceiling',
    unordered: true,
    args: ['-p', 'hi', '--yolo'],
    env: ceiling,
    replies: [
      use(['Monitor', { description: 'ceiling watch', command: 'sleep 30', timeout_ms: 60000 }]),
      hello,
      say('never'),
    ],
    exit: 0,
    requests: 2,
  },
  {
    name: 'monitor-subagent-foreground',
    unordered: true,
    args: ['-p', 'hi', '--yolo'],
    replies: [
      use(agent('mon-fg')),
      hello,
    ],
    agents: {
      'mon-fg': [
        use(['Monitor', { description: 'fg watch', command: 'sleep 10', timeout_ms: 30000 }]),
        say('subagent done'),
      ],
    },
    exit: 0,
    requests: 4,
  },
  {
    name: 'monitor-hooks',
    unordered: true,
    differs: ['stderr'],
    args: ['-p', 'hi', '--yolo'],
    settings: {
      hooks: {
        PreToolUse: [
          {
            matcher: 'Monitor',
            hooks: [
              {
                type: 'command',
                if: 'Monitor(echo blocked*)',
                command: "printf '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"hook blocked monitor\"}}'",
              },
            ],
          },
        ],
      },
    },
    replies: [
      use(
        ['Monitor', { description: 'hook denied', command: 'echo blocked-cmd', timeout_ms: 5000 }],
        ['Monitor', { description: 'hook allowed', command: 'sleep 0.3; echo passed-cmd', timeout_ms: 5000 }],
      ),
      hello,
      say('after hook'),
    ],
    exit: 0,
    requests: 3,
  },
  // ---- EnterWorktree / ExitWorktree (main session)
  {
    name: 'enter-exit-worktree-basic',
    args: ['-p', 'hi', '--yolo'],
    setup:
      'git init -q . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init',
    replies: [
      use(['EnterWorktree', { name: 'feat-basic' }]),
      use(['Bash', { command: 'pwd -P' }]),
      use(['Write', { file_path: 'new-in-wt.txt', content: 'from-worktree\n' }]),
      use(['Read', { file_path: 'new-in-wt.txt' }]),
      use(['Glob', { pattern: '*.txt' }]),
      use(['Grep', { pattern: 'from-worktree' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      use(['ExitWorktree', { action: 'keep' }]),
      use(['Bash', { command: 'pwd -P' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('.qoder/worktrees/feat-basic')) errs.push('missing worktree path in tool results');
      if (!msgs.includes('from-worktree')) errs.push('missing file written/read/grepped in worktree');
      if (!msgs.includes('uncommitted file(s)')) errs.push('ExitWorktree(remove) did not refuse uncommitted file');
      if (!msgs.includes('Exited worktree. Your work is preserved')) errs.push('ExitWorktree(keep) did not report preservation');
      return errs;
    },
    exit: 0,
    requests: 10,
  },
  {
    name: 'enter-exit-worktree-remove-clean-and-discard',
    args: ['-p', 'hi', '--yolo'],
    setup:
      'git init -q . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init',
    replies: [
      use(['EnterWorktree', { name: 'clean-wt' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      use(['EnterWorktree', { name: 'dirty-wt' }]),
      use(['Bash', { command: 'echo c > c.txt && git add c.txt && git -c user.name=t -c user.email=t@e commit -qm wt && echo u > u.txt' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      use(['ExitWorktree', { action: 'remove', discard_changes: true }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('Exited and removed worktree at')) errs.push('clean remove failed');
      if (!msgs.includes('1 uncommitted file(s) and 1 unpushed commit(s)')) errs.push('dirty remove refusal missing file & commit counts');
      return errs;
    },
    exit: 0,
    requests: 7,
  },
  {
    name: 'enter-worktree-attach-existing',
    args: ['-p', 'hi', '--yolo'],
    setup:
      'git init -q . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init && ' +
      'git worktree add -q -b existing-branch .qoder/worktrees/pre-existing',
    replies: [
      use(['EnterWorktree', { path: '.qoder/worktrees/pre-existing' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      use(['ExitWorktree', { action: 'keep' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('Entered worktree at')) errs.push('attach did not enter existing worktree');
      if (!msgs.includes('does not own the worktree')) errs.push('attach allowed remove on non-owned worktree');
      if (!msgs.includes('Exited worktree. Your work is preserved')) errs.push('attach keep failed');
      return errs;
    },
    exit: 0,
    requests: 4,
  },
  {
    name: 'enter-exit-worktree-deny-preserved',
    differs: ['stdout', 'request'],
    args: ['-p', 'hi', '--permission-mode', 'dontAsk'],
    setup:
      'git init -q . && git config user.name t && git config user.email t@e && mkdir -p .qoder && ' +
      'printf \'{"permissions":{"deny":["Read(/secret.txt)","Edit(/protected.txt)"]}}\' > .qoder/settings.json && ' +
      'printf "topsecret\\n" > secret.txt && printf "orig\\n" > protected.txt && printf "ok\\n" > ok.txt && ' +
      'printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init',
    replies: [
      use(['EnterWorktree', { name: 'deny-wt' }]),
      use(['Read', { file_path: 'secret.txt' }]),
      use(['Edit', { file_path: 'protected.txt', old_string: 'orig', new_string: 'hacked' }]),
      use(['Write', { file_path: '<ws>/outside.txt', content: 'escape\n' }]),
      use(['Read', { file_path: 'ok.txt' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (msgs.includes('topsecret')) errs.push('Read deny rule was bypassed inside worktree');
      if (!msgs.includes('denied by a projectSettings rule')) errs.push('expected projectSettings deny inside worktree');
      if (!msgs.includes('ok\\n')) errs.push('allowed file Read inside worktree failed');
      return errs;
    },
    exit: 0,
    requests: 7,
  },
  {
    name: 'enter-exit-worktree-plan-mode',
    differs: ['stdout', 'request'],
    args: ['-p', 'hi', '--permission-mode', 'plan'],
    setup:
      'git init -q . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init',
    replies: [
      use(['EnterWorktree', { name: 'plan-wt' }]),
      use(['Write', { file_path: 'blocked.txt', content: 'no\n' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('Created worktree at')) errs.push('EnterWorktree failed in plan mode');
      if (!msgs.includes('Exited and removed worktree')) errs.push('ExitWorktree failed in plan mode');
      if (!msgs.includes('Plan mode is active')) errs.push('Write was not denied in plan mode inside worktree');
      return errs;
    },
    exit: 0,
    requests: 4,
  },
  {
    name: 'enter-exit-worktree-excluded',
    args: ['-p', 'hi', '--disallowed-tools', 'EnterWorktree,ExitWorktree'],
    replies: [hello],
    zigCheck: (zig) => {
      const tools = zig.requests[0]?.body?.shared_tools ?? [];
      const errs: string[] = [];
      if (tools.includes('EnterWorktree') || tools.includes('ExitWorktree')) errs.push('disallowed worktree tools still declared');
      return errs;
    },
    exit: 0,
    requests: 1,
  },
  {
    name: 'enter-exit-worktree-tools-exclude-setting',
    args: ['-p', 'hi'],
    settings: { tools: { exclude: ['EnterWorktreeTool', 'ExitWorktreeTool'] } },
    replies: [hello],
    zigCheck: (zig) => {
      const tools = zig.requests[0]?.body?.shared_tools ?? [];
      const errs: string[] = [];
      if (tools.includes('EnterWorktree') || tools.includes('ExitWorktree')) errs.push('tools.exclude class aliases did not exclude worktree tools');
      return errs;
    },
    exit: 0,
    requests: 1,
  },
  {
    name: 'enter-exit-worktree-hooks',
    args: ['-p', 'hi', '--yolo'],
    settings: {
      hooks: {
        WorktreeCreate: [{
          hooks: [{
            type: 'command',
            command: 'd="$PWD/.hook-wt"; mkdir -p "$d"; printf \'{"hookSpecificOutput":{"hookEventName":"WorktreeCreate","worktreePath":"%s"}}\' "$d"',
          }],
        }],
        WorktreeRemove: [{
          hooks: [{
            type: 'command',
            command: 'python3 -c \'import json,os,shutil,sys; p=json.load(sys.stdin)["worktree_path"]; shutil.rmtree(p, ignore_errors=True); print(json.dumps({"hookSpecificOutput":{"hookEventName":"WorktreeRemove","status":"removed"}}))\'',
          }],
        }],
      },
    },
    replies: [
      use(['EnterWorktree', { name: 'hook-wt' }]),
      use(['Bash', { command: 'pwd -P' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      use(['ExitWorktree', { action: 'remove', discard_changes: true }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('(hook-based)')) errs.push('WorktreeCreate hook did not create hook-based worktree');
      if (!msgs.includes('.hook-wt')) errs.push('Bash cwd did not follow hook-based worktree');
      if (!msgs.includes('Could not verify worktree state')) errs.push('hook-based remove did not require discard_changes when unverified');
      if (!msgs.includes('Exited and removed worktree')) errs.push('WorktreeRemove hook did not remove worktree');
      return errs;
    },
    exit: 0,
    requests: 5,
  },
  {
    name: 'enter-exit-worktree-errors',
    args: ['-p', 'hi', '--yolo'],
    replies: [
      use(['ExitWorktree', { action: 'keep' }]),
      use(['EnterWorktree', { name: 'a', path: '/tmp' }]),
      use(['EnterWorktree', { name: '../bad' }]),
      use(['EnterWorktree', { name: 'no-repo' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('No-op: there is no active EnterWorktree session to exit')) errs.push('missing no-active-worktree message');
      if (!msgs.includes('Provide at most one of `name` or `path`')) errs.push('missing mutual exclusion message');
      if (!msgs.includes('must not contain')) errs.push('missing invalid slug message');
      if (!msgs.includes('is not inside a Git repository')) errs.push('missing non-git message');
      return errs;
    },
    exit: 0,
    requests: 5,
  },
  {
    name: 'enter-worktree-no-persistence',
    args: ['-p', 'hi', '--yolo', '--no-session-persistence'],
    setup:
      'git init -q . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && git add . && git commit -qm init',
    replies: [
      use(['EnterWorktree', { name: 'nopersist' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      return msgs.includes('Worktree entry requires session persistence') ? [] : ['expected no-persistence refusal'];
    },
    exit: 0,
    requests: 2,
  },
  {
    name: 'enter-exit-worktree-behind-origin',
    args: ['-p', 'hi', '--yolo'],
    setup:
      'git init -q -b main . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm c1 && ' +
      'git clone -q --bare . ../origin.git && git remote add origin ../origin.git && git fetch -q origin && ' +
      'git clone -q ../origin.git ../peer && ' +
      '(cd ../peer && git config user.name t && git config user.email t@e && printf "ahead\\n" > ahead.txt && git add ahead.txt && git commit -qm c2 && git push -q origin main) && ' +
      'git fetch -q origin',
    replies: [
      use(['EnterWorktree', { name: 'behind-wt' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      use(['EnterWorktree', { name: 'behind-wt' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('Exited and removed worktree at')) errs.push('clean remove behind origin failed');
      return errs;
    },
    exit: 0,
    requests: 5,
  },
  {
    name: 'enter-exit-worktree-failed-remove-retry',
    args: ['-p', 'hi', '--yolo'],
    setup:
      'git init -q -b main . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init',
    replies: [
      use(['EnterWorktree', { name: 'lock-wt' }]),
      use(['Bash', { command: 'git worktree lock .' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      use(['Bash', { command: 'pwd -P' }]),
      use(['Bash', { command: 'git worktree unlock .' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('The session remains in the worktree so it can be inspected or retried.')) errs.push('failed remove did not stay in worktree');
      if (!msgs.includes('Exited and removed worktree at')) errs.push('retry after unlock did not remove worktree');
      return errs;
    },
    exit: 0,
    requests: 7,
  },
  {
    name: 'enter-worktree-leftover-branch',
    differs: ['stdout', 'request'],
    args: ['-p', 'hi', '--yolo'],
    setup:
      'git init -q -b main . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init && ' +
      'git branch worktree-at-base HEAD && ' +
      'git checkout -qb worktree-diverged && printf "div\\n" > div.txt && git add div.txt && git commit -qm div && git checkout -q main',
    replies: [
      use(['EnterWorktree', { name: 'diverged' }]),
      use(['EnterWorktree', { name: 'at-base' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      use(['Bash', { command: 'git branch --list worktree-at-base' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('Refusing to reset existing worktree branch')) errs.push('diverged leftover branch was not refused');
      if (!msgs.includes('Created worktree at')) errs.push('leftover branch at base was not reused');
      if (!msgs.includes('Exited and removed worktree at')) errs.push('reused worktree remove failed');
      if (!msgs.includes('worktree-at-base')) errs.push('pre-existing reused branch worktree-at-base was deleted');
      return errs;
    },
    exit: 0,
    requests: 5,
  },
  {
    name: 'enter-worktree-takeover-by-name',
    args: ['-p', 'hi', '--yolo'],
    setup:
      'git init -q -b main . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init && ' +
      'git worktree add -q -b worktree-stale-wt .qoder/worktrees/stale-wt && ' +
      'git rev-parse HEAD > .git/worktrees/stale-wt/QODER_BASE && ' +
      'printf \'{"version":1,"ownerSessionId":"other-ended-session","ownerPid":0}\\n\' > .git/worktrees/stale-wt/qoder-worktree.json',
    replies: [
      use(['EnterWorktree', { path: '.qoder/worktrees/stale-wt' }]),
      use(['EnterWorktree', { name: 'stale-wt' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('is owned by another active Qoder session')) errs.push('path attach did not refuse deactivated other-session owner');
      if (!msgs.includes('(resumed existing worktree)')) errs.push('takeover by name did not resume worktree');
      if (!msgs.includes('Exited and removed worktree at')) errs.push('taken-over worktree remove failed');
      return errs;
    },
    exit: 0,
    requests: 4,
  },
  {
    name: 'enter-worktree-path-rules',
    args: ['-p', 'hi', '--yolo'],
    setup:
      'mkdir -p nested && (cd nested && git init -q -b main . && git config user.name t && git config user.email t@e && ' +
      'printf "n\\n" > n.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init && ' +
      'git worktree add -q -b n1 .qoder/worktrees/n1 && ' +
      'git worktree add -q -b n2 .qoder/worktrees/n2 && ' +
      'git worktree add -q -b ext ../nested-ext)',
    replies: [
      use(['EnterWorktree', { path: 'nested/.qoder/worktrees/n1' }]),
      use(['EnterWorktree', { path: '../../../../nested-ext' }]),
      use(['EnterWorktree', { path: '../n2' }]),
      use(['ExitWorktree', { action: 'keep' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('Entered worktree at')) errs.push('nested repo attach failed');
      if (!msgs.includes('is not a Qoder-managed worktree of the current repository')) errs.push('mid-worktree switch to non-managed worktree was not refused');
      if (!msgs.includes('Exited worktree. Your work is preserved')) errs.push('exit keep failed');
      return errs;
    },
    exit: 0,
    requests: 5,
  },
  {
    name: 'enter-exit-worktree-switched-branch',
    differs: ['stdout', 'request'],
    args: ['-p', 'hi', '--yolo'],
    setup:
      'git init -q -b main . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init && ' +
      'git branch user-keep HEAD',
    replies: [
      use(['EnterWorktree', { name: 'sw-wt' }]),
      use(['Bash', { command: 'git checkout -q user-keep' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      use(['Bash', { command: 'git branch --list user-keep worktree-sw-wt' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('Exited and removed worktree at')) errs.push('remove after branch switch failed');
      if (!msgs.includes('user-keep')) errs.push('pre-existing user-keep branch was deleted');
      if (msgs.includes('worktree-sw-wt\\n')) errs.push('session-created branch worktree-sw-wt was left behind');
      return errs;
    },
    exit: 0,
    requests: 5,
  },
  {
    name: 'enter-worktree-subdir-refused',
    args: ['-p', 'hi', '--yolo'],
    setup:
      'git init -q -b main . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init && ' +
      'git worktree add -q -b wt-sub .qoder/worktrees/root-wt && mkdir -p .qoder/worktrees/root-wt/sub',
    replies: [
      use(['EnterWorktree', { path: '.qoder/worktrees/root-wt/sub' }]),
      use(['EnterWorktree', { path: '.qoder/worktrees/root-wt' }]),
      use(['ExitWorktree', { action: 'keep' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('not registered by git')) errs.push('subdirectory of registered worktree was not refused');
      if (!msgs.includes('Entered worktree at')) errs.push('registered worktree root attach failed');
      if (!msgs.includes('Exited worktree. Your work is preserved')) errs.push('exit keep failed');
      return errs;
    },
    exit: 0,
    requests: 4,
  },
  {
    name: 'enter-exit-worktree-ignored-files',
    differs: ['stdout', 'request'],
    args: ['-p', 'hi', '--yolo'],
    setup:
      'git init -q -b main . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n*.env\\nnode_modules/\\nbuild/\\n" > .gitignore && ' +
      'git add . && git commit -qm init',
    replies: [
      use(['EnterWorktree', { name: 'ign-wt' }]),
      use(['Write', { file_path: 'written.env', content: 'W=1\n' }]),
      use(['Bash', { command: 'echo B=1 > bash.env && mkdir -p node_modules/pkg build && echo m > node_modules/pkg/index.js && echo o > build/app.o' }]),
      use(['ExitWorktree', { action: 'remove' }]),
      use(['ExitWorktree', { action: 'remove', discard_changes: true }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('written.env') || !msgs.includes('bash.env')) errs.push('refusal did not list created ignored files');
      if (!msgs.includes('ignored file(s)')) errs.push('refusal did not report ignored files');
      if (!msgs.includes('Exited and removed worktree at')) errs.push('discard_changes remove failed');
      return errs;
    },
    exit: 0,
    requests: 6,
  },
  // ---- --worktree startup CLI flag ------------------------------------------
  {
    name: 'worktree-flag-basic',
    args: ['-p', 'hi', '--worktree', 'feat-cli', '--yolo', '--session-id', sessionId],
    setup:
      'git init -q -b main . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init',
    replies: [
      use(['Bash', { command: 'pwd -P' }]),
      use(['Write', { file_path: 'wt-file.txt', content: 'from-cli-wt\n' }]),
      use(['ExitWorktree', { action: 'keep' }]),
      use(['Bash', { command: 'pwd -P' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('.qoder/worktrees/feat-cli')) errs.push('startup --worktree did not enter .qoder/worktrees/feat-cli');
      if (!msgs.includes('Exited worktree. Your work is preserved')) errs.push('ExitWorktree(keep) after --worktree failed');
      return errs;
    },
    exit: 0,
    requests: 5,
  },
  {
    name: 'worktree-flag-resume',
    args: ['-p', 'first', '--worktree', 'keep-cli', '--yolo', '--session-id', sessionId],
    setup:
      'git init -q -b main . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && printf ".qoder/\\n" > .gitignore && git add . && git commit -qm init',
    replies: [
      use(['Bash', { command: 'pwd -P' }]),
      say('one'),
      use(['Bash', { command: 'pwd -P' }]),
      say('two'),
    ],
    then: [['-p', 'second', '--resume', sessionId, '--yolo']],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('.qoder/worktrees/keep-cli')) errs.push('--resume after --worktree did not restore worktree cwd');
      return errs;
    },
    exit: 0,
    requests: 4,
  },
  {
    name: 'worktree-flag-hook',
    args: ['-p', 'hi', '--worktree', 'hook-cli', '--yolo'],
    settings: {
      hooks: {
        WorktreeCreate: [{
          hooks: [{
            type: 'command',
            command: 'd="$PWD/.hook-cli-wt"; mkdir -p "$d"; printf \'{"hookSpecificOutput":{"hookEventName":"WorktreeCreate","worktreePath":"%s"}}\' "$d"',
          }],
        }],
      },
    },
    replies: [
      use(['Bash', { command: 'pwd -P' }]),
      hello,
    ],
    zigCheck: (zig) => {
      const msgs = JSON.stringify(zig.requests.at(-1)?.body?.messages ?? []);
      const errs: string[] = [];
      if (!msgs.includes('.hook-cli-wt')) errs.push('--worktree did not run WorktreeCreate hook');
      return errs;
    },
    exit: 0,
    requests: 2,
  },
  {
    name: 'worktree-flag-no-persistence',
    args: ['-p', 'hi', '--worktree', 'no-persist', '--no-session-persistence'],
    setup:
      'git init -q -b main . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && git add . && git commit -qm init',
    replies: [hello],
    exit: 1,
    requests: 0,
  },
  {
    name: 'worktree-flag-bad-name',
    args: ['-p', 'hi', '--worktree', '../escape'],
    setup:
      'git init -q -b main . && git config user.name t && git config user.email t@e && ' +
      'printf "base\\n" > file.txt && git add . && git commit -qm init',
    replies: [hello],
    exit: 1,
    requests: 0,
  },
  // ---- goal tools -----------------------------------------------------------
  {
    name: 'goal-lifecycle',
    args: ['-p', 'create and finish a goal', '--session-id', sessionId],
    replies: [
      use(['GetGoal', {}]),
      use(['CreateGoal', { objective: 'Build feature X', max_turns: 5 }]),
      use(['GetGoal', {}]),
      use(['CreateGoal', { objective: 'Duplicate goal' }]),
      use(['UpdateGoal', { status: 'complete' }]),
      use(['GetGoal', {}]),
      say('all done'),
      use(['GetGoal', {}]),
      say('verified empty'),
    ],
    then: [['-p', 'check goal after completion', '--resume', sessionId]],
    exit: 0,
    requests: 9,
  },
  {
    name: 'goal-validation-and-errors',
    args: ['-p', 'test goal errors'],
    replies: [
      use(['UpdateGoal', { status: 'complete' }]),
      use(['CreateGoal', { objective: '   ' }]),
      use(['CreateGoal', { objective: 'bad turns', max_turns: 0 }]),
      use(['CreateGoal', { objective: 'bad turns 2', max_turns: -2 }]),
      use(['CreateGoal', { objective: 'extra param', nope: true }]),
      use(['UpdateGoal', { status: 'paused' }]),
      use(['CreateGoal', { objective: 'Real goal', max_turns: 4 }]),
      use(['UpdateGoal', { status: 'blocked' }]),
      use(['UpdateGoal', { status: 'blocked' }]),
      use(['CreateGoal', { objective: 'While blocked' }]),
      use(['UpdateGoal', { status: 'complete' }]),
      use(['CreateGoal', { objective: 'Recreated goal', max_turns: -1 }]),
      use(['GetGoal', {}]),
      use(['UpdateGoal', { status: 'complete' }]),
      say('done'),
    ],
    exit: 0,
    requests: 15,
  },
  {
    name: 'goal-continuation-cadence',
    args: ['-p', 'work until paused', '--session-id', sessionId],
    replies: [
      use(['CreateGoal', { objective: 'Ship <v1> & docs', max_turns: 7 }]),
      say('step 1'),
      say('step 2'),
      say('step 3'),
      say('step 4'),
      say('step 5'),
      say('step 6'),
      say('step 7'),
      use(['GetGoal', {}]),
      say('checked paused'),
    ],
    then: [['-p', 'inspect paused goal', '--resume', sessionId]],
    exit: 0,
    requests: 10,
  },
  {
    name: 'goal-unlimited-max-turns',
    args: ['-p', 'unlimited goal bounded by max-turns', '--max-turns', '3', '--session-id', sessionId],
    replies: [
      use(['CreateGoal', { objective: 'Never ending', max_turns: -1 }]),
      say('step 1'),
      say('step 2'),
    ],
    exit: 1,
    requests: 3,
  },
  {
    name: 'goal-unlimited-no-max-turns',
    differs: ['exit', 'stdout', 'stderr', 'request'],
    zigExit: 0,
    args: ['-p', 'unlimited goal with max-turns 0', '--max-turns', '0', '--session-id', sessionId],
    env: { ZODER_TEST_TOOLS: '1', ZODER_TEST_GOAL_CONTINUATION_CAP: '3' },
    replies: [
      use(['CreateGoal', { objective: 'Runaway', max_turns: -1 }]),
      say('step 1'),
      say('step 2'),
      say('step 3'),
      say('step 4'),
      httpError(400, { message: 'mock exhausted' }),
    ],
    zigCheck: (zig) => {
      const errs: string[] = [];
      if (zig.requests.length !== 5) errs.push(`expected 5 requests, got ${zig.requests.length}`);
      if (!zig.stderr.includes('safety limit')) errs.push(`expected safety limit note on stderr, got ${JSON.stringify(zig.stderr)}`);
      return errs;
    },
    exit: 1,
  },
  {
    name: 'goal-stop-hook-blocks',
    differs: ['stderr'],
    args: ['-p', 'goal plus blocking stop hook'],
    settings: hooks({
      Stop: [
        sh(
          'if [ ! -f .hook_once ]; then touch .hook_once; echo \'{"decision":"block","reason":"user stop hook says keep going"}\'; fi',
        ),
      ],
    }),
    replies: [
      use(['CreateGoal', { objective: 'Short goal', max_turns: 2 }]),
      say('turn 1'),
      say('turn 2'),
      say('after user hook'),
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'goal-stop-hook-stops',
    differs: ['stderr'],
    args: ['-p', 'goal plus continue false stop hook'],
    settings: hooks({
      Stop: [sh('echo \'{"continue":false,"stopReason":"halt goal now"}\'')],
    }),
    replies: [
      use(['CreateGoal', { objective: 'Should halt', max_turns: 5 }]),
      say('stopping'),
    ],
    exit: 0,
    requests: 2,
  },
  {
    name: 'goal-disable-all-hooks',
    args: ['-p', 'goal with hooks disabled'],
    settings: { disableAllHooks: true },
    replies: [
      use(['CreateGoal', { objective: 'No stop hook', max_turns: 5 }]),
      say('done after one turn'),
    ],
    exit: 0,
    requests: 2,
  },
  {
    name: 'goal-permissions-and-exclude',
    args: ['-p', 'test goal permissions', '--disallowed-tools', 'UpdateGoal'],
    settings: {
      permissions: { deny: ['CreateGoal'] },
      tools: { exclude: ['GetGoalTool'] },
    },
    replies: [
      use(['CreateGoal', { objective: 'denied' }], ['GetGoal', {}], ['UpdateGoal', { status: 'complete' }]),
      say('all refused'),
    ],
    exit: 0,
    requests: 2,
  },
  {
    name: 'goal-tools-flag',
    args: ['-p', 'only goal tools', '--tools', 'GetGoal,CreateGoal,UpdateGoal'],
    omitted: [' - Prefer dedicated tools over Bash'],
    replies: [
      use(['CreateGoal', { objective: 'Focused', max_turns: 3 }]),
      use(['UpdateGoal', { status: 'complete' }]),
      say('finished'),
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'goal-plan-mode',
    differs: ['stdout', 'request'],
    args: ['-p', 'goal in plan mode', '--permission-mode', 'plan'],
    replies: [
      use(['CreateGoal', { objective: 'Plan goal', max_turns: 3 }]),
      use(['GetGoal', {}]),
      use(['UpdateGoal', { status: 'complete' }]),
      say('planned'),
    ],
    zigCheck: (zig) => {
      const errs: string[] = [];
      if (zig.requests.length !== 4) errs.push(`expected 4 requests, got ${zig.requests.length}`);
      const init = zig.stdout.find((f: any) => f.type === 'system' && f.subtype === 'init');
      if (init?.permissionMode !== 'plan') errs.push(`expected plan permissionMode, got ${init?.permissionMode}`);
      const results = JSON.stringify(zig.stdout);
      if (!results.includes('Plan goal') || !results.includes('Goal achieved.')) errs.push('goal tools did not succeed in plan mode');
      return errs;
    },
    exit: 0,
    requests: 4,
  },
  {
    name: 'goal-subagents',
    args: ['-p', 'subagents cannot touch goal', '--yolo'],
    files: {
      '.qoder/agents/goaltry.md': md('name: goaltry\ndescription: Tries goal tools\ntools: Read, CreateGoal, GetGoal, UpdateGoal', 'Try calling GetGoal.'),
    },
    replies: [
      use(['CreateGoal', { objective: 'Main only', max_turns: 4 }]),
      use(agent('run sub', { subagent_type: 'goaltry' })),
      use(['GetGoal', {}]),
      use(['UpdateGoal', { status: 'complete' }]),
      say('main done'),
    ],
    agents: {
      'run sub': [use(['GetGoal', {}]), say('no goal tool')],
    },
    exit: 0,
    requests: 7,
  },
  {
    name: 'goal-resume-continue-fork',
    args: ['-p', 'start goal', '--max-turns', '2', '--session-id', sessionId],
    replies: [
      // Run 1: creates goal and hits --max-turns 2 (goal active, turns_used=1)
      use(['CreateGoal', { objective: 'Multi-run goal', max_turns: 4 }]),
      say('partial'),
      // Run 2 (--fork-session): sees no goal
      use(['GetGoal', {}]),
      say('fork has no goal'),
      // Run 3 (--continue on original? use explicit --resume sessionId): sees goal and completes it
      use(['GetGoal', {}]),
      use(['UpdateGoal', { status: 'complete' }]),
      say('completed on resume'),
    ],
    then: [
      ['-p', 'check fork', '--resume', sessionId, '--fork-session', '--session-id', otherId],
      ['-p', 'finish original', '--resume', sessionId],
    ],
    exit: 0,
    requests: 7,
  },
  {
    name: 'goal-compact',
    unordered: true,
    provider: small,
    files: { b1: 'one\n', b2: 'two\n' },
    args: ['-p', 'goal survives auto-compact', '--yolo'],
    replies: [
      use(['CreateGoal', { objective: 'Survives compact', max_turns: 4 }]),
      sized(use(['Read', { file_path: '<ws>/b1' }]), 45_000),
      say('<analysis>a</analysis>\n<summary>\nCompacted mid-goal.\n</summary>'),
      use(['GetGoal', {}]),
      use(['UpdateGoal', { status: 'complete' }]),
      say('done after compact'),
    ],
    differs: counts(5),
    exit: 0,
    requests: 6,
  },
  {
    name: 'goal-background-wait',
    unordered: true,
    args: ['-p', 'goal with background command', '--yolo'],
    replies: [
      use(['CreateGoal', { objective: 'Wait for bg', max_turns: 3 }]),
      use(['Bash', { command: 'sleep 1; echo bg-done', run_in_background: true, description: 'bg job' }]),
      say('waiting for bg'),
      // Triggered by background command notification; goal still active with 0 turns used so far!
      use(['GetGoal', {}]),
      use(['UpdateGoal', { status: 'complete' }]),
      say('bg finished and goal complete'),
    ],
    exit: 0,
    requests: 6,
  },
  {
    name: 'goal-interrupt',
    args: ['-p', 'interrupt active goal', '--session-id', sessionId],
    setup:
      `python3 -c "import json, os, re, pathlib; cwd = os.getcwd(); enc = re.sub(r'[^A-Za-z0-9]', '-', cwd); p = pathlib.Path(os.environ['HOME']) / '.qoder' / 'projects' / enc / 'goals'; p.mkdir(parents=True, exist_ok=True); (p / '${sessionId}.json').write_text(json.dumps({'id':'1700000000000-abcdef','objective':'Interrupted work','status':'active','maxTurns':10,'turnsUsed':0,'timeUsedSeconds':0,'createdAt':1700000000000,'updatedAt':1700000000000}))"`,
    signal: 'SIGINT',
    replies: [{ body: chat.text('partial'), hang: true }],
    exit: 130,
  },
  {
    name: 'goal-checkin-idle',
    unordered: true,
    differs: ['stdout', 'request'],
    args: ['-p', 'goal idle checkin', '--yolo'],
    env: {
      ZODER_TEST_TOOLS: '1',
      ZODER_TEST_GOAL_CHECKIN_MS: '300',
      ZODER_TEST_GOAL_BUSY_MS: '50',
      QODERCLI_PRINT_BG_WAIT_CEILING_MS: '10000',
    },
    replies: [
      use(['CreateGoal', { objective: 'Wait for slow bg', max_turns: 3 }]),
      use(['Bash', { command: 'sleep 1.2; echo slow-done', run_in_background: true, description: 'slow job' }]),
      say('waiting for slow job'),
      // Triggered by idle check-in before slow job finishes
      say('still waiting after checkin'),
      // Triggered by background task completion notification
      use(['UpdateGoal', { status: 'complete' }]),
      say('slow job done and goal complete'),
    ],
    zigCheck: (zig) => {
      const errs: string[] = [];
      const reqText = JSON.stringify(zig.requests);
      if (!reqText.includes('Goal check-in: background work still running')) {
        errs.push('expected idle Goal check-in notification in requests');
      }
      if (!JSON.stringify(zig.stdout).includes('Goal achieved.')) {
        errs.push('expected goal completion after background job finished');
      }
      return errs;
    },
    exit: 0,
  },
  {
    name: 'goal-slash-pause-resume-clear',
    args: ['-p', '/goal Ship feature --turns 2', '--session-id', sessionId],
    replies: [
      // Run 1: /goal Ship feature --turns 2 runs 2 turns and auto-pauses
      say('working 1'),
      say('working 2'),
      // Run 2: /goal status (direct output, no model call)
      // Run 3: /goal resume across --resume extends turn budget and completes
      use(['GetGoal', {}]),
      use(['UpdateGoal', { status: 'complete' }]),
      say('completed after slash resume'),
      // Run 4: /goal status (empty after completion)
    ],
    then: [
      ['-p', '/goal status', '--resume', sessionId],
      ['-p', '/goal resume', '--resume', sessionId],
      ['-p', '/goal status', '--resume', sessionId],
    ],
    exit: 0,
    requests: 5,
  },
  {
    name: 'goal-slash-blocked-resume-and-pause-clear',
    args: ['-p', '/goal Unblock me --turns 4', '--session-id', sessionId],
    replies: [
      // Run 1: mark blocked
      use(['UpdateGoal', { status: 'blocked' }]),
      say('blocked now'),
      // Run 2: /goal resume revives blocked goal -> pause in Run 3 -> clear in Run 4
      say('resumed once'),
      use(['UpdateGoal', { status: 'complete' }]),
      say('done after resume'),
    ],
    then: [
      ['-p', '/goal resume', '--resume', sessionId],
      ['-p', '/goal clear', '--resume', sessionId],
    ],
    exit: 0,
    requests: 5,
  },
  {
    name: 'goal-slash-invalid-turns',
    args: ['-p', '/goal Work --turns abc'],
    replies: [],
    exit: 1,
    requests: 0,
  },
  {
    name: 'goal-slash-missing-objective',
    args: ['-p', '/goal --turns 5'],
    replies: [],
    exit: 1,
    requests: 0,
  },
  {
    name: 'goal-slash-pause-backtrack-clear',
    args: ['-p', '/goal status check pods', '--max-turns', '1', '--session-id', sessionId],
    replies: [
      // Run 1: /goal status check pods backtracks to set objective and hits --max-turns 1 (goal stays active)
      say('started backtracked goal'),
      // Run 2: /goal pause (direct output, exit 0)
      // Run 3: /goal status (shows paused, exit 0)
      // Run 4: /goal clear (direct output, exit 0)
      // Run 5: /goal resume (no goal -> direct output, exit 0)
    ],
    then: [
      ['-p', '/goal pause', '--resume', sessionId],
      ['-p', '/goal status', '--resume', sessionId],
      ['-p', '/goal clear', '--resume', sessionId],
      ['-p', '/goal resume', '--resume', sessionId],
    ],
    exit: 0,
    requests: 1,
  },
  {
    name: 'goal-slash-stream-json',
    args: ['-p', '--input-format', 'stream-json', '--output-format', 'stream-json', '--session-id', sessionId],
    stdin:
      JSON.stringify({ type: 'user', message: { role: 'user', content: '/goal Stream work --turns 1' } }) + '\n' +
      JSON.stringify({ type: 'user', message: { role: 'user', content: '/goal status' } }) + '\n' +
      JSON.stringify({ type: 'user', message: { role: 'user', content: '/goal resume' } }) + '\n',
    replies: [
      say('stream turn 1'),
      use(['UpdateGoal', { status: 'complete' }]),
      say('stream completed'),
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'goal-slash-user-prompt-submit-hook',
    args: ['-p', '--input-format', 'stream-json', '--output-format', 'stream-json', '--session-id', sessionId],
    settings: hooks({
      UserPromptSubmit: [json({ decision: 'block', reason: 'prompt blocked' })],
    }),
    stdin:
      user('/goal New blocked goal --turns 3') +
      user('/goal pause') +
      user('/goal status') +
      user('/goal resume') +
      user('/goal status') +
      user('/goal clear') +
      user('/goal status'),
    replies: [],
    exit: 0,
    requests: 0,
  },

  // ---- e219ffcd0b parity coverage: output limit recovery, tool errors, headless control, bash env, hooks
  {
    name: 'max-tokens-next-turn',
    args: streamIn,
    stdin: user('first') + user('second', { priority: 'later' }),
    replies: [{ body: chat.text('cut ') + chat.end('length') }, say('recovered'), say('next turn')],
    exit: 0,
    requests: 3,
  },
  {
    name: 'tool-errors-validation',
    args: ['-p', 'check tool errors', '--yolo'],
    files: { 'a.txt': 'hello\nworld\n' },
    replies: [
      use(
        ['Read', {}],
        ['Read', { file_path: '<ws>/a.txt', offset: -1 }],
        ['Read', { file_path: '<ws>/missing.txt' }],
        ['Edit', { file_path: '<ws>/a.txt', old_string: 'absent', new_string: 'x' }],
        ['TaskStop', {}],
        ['CronList', { unexpected: 1 }],
        ['CronDelete', { id: 'no-such-job' }],
        ['Monitor', {}],
        ['ExitWorktree', { action: 'drop' }],
      ),
      say('handled errors'),
    ],
    exit: 0,
    requests: 2,
  },
  {
    name: 'stream-control-requests',
    args: streamIn,
    other: { models: [{ model: 'm2' }] },
    stdin:
      JSON.stringify({ type: 'keep_alive' }) + '\n' +
      JSON.stringify({ type: 'control_request', request_id: 'r5', request: { subtype: 'cancel_async_message', message_uuid: 'missing-id' } }) + '\n' +
      JSON.stringify({ type: 'control_request', request_id: 'r6', request: { subtype: 'mcp_status' } }) + '\n' +
      JSON.stringify({ type: 'control_request', request_id: 'r1', request: { subtype: 'set_model', model: 'stream-control-requests-other/m2' } }) + '\n' +
      JSON.stringify({ type: 'control_request', request_id: 'r3', request: { subtype: 'set_permission_mode', mode: 'acceptEdits' } }) + '\n' +
      JSON.stringify({ type: 'control_request', request_id: 'r4', request: { subtype: 'set_permission_mode', mode: 'bogus' } }) + '\n' +
      user('hello after control'),
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'stream-mid-turn-join',
    args: [...streamIn, '--yolo'],
    stdin:
      user('first') +
      user('joined mid turn', { uuid: '11111111-1111-4111-8111-111111111111' }) +
      user('separate turn', { priority: 'later' }),
    replies: [
      use(['Bash', { command: 'sleep 0.2; echo ok' }]),
      say('saw joined'),
      say('saw later'),
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'stream-exit-last-result',
    args: streamIn,
    stdin: user('first') + user('second', { priority: 'later' }),
    replies: [httpError(400, { message: 'bad first turn' }), say('second ok')],
    exit: 0,
    requests: 2,
  },
  {
    name: 'stream-exit-last-error',
    args: streamIn,
    stdin: user('first') + user('second', { priority: 'later' }),
    replies: [say('first ok'), httpError(400, { message: 'bad second turn' })],
    exit: 1,
    requests: 2,
  },
  {
    name: 'bash-timeout-env',
    unordered: true,
    args: ['-p', 'check bash timeouts', '--yolo'],
    env: {
      QODER_BASH_DEFAULT_TIMEOUT_MS: '700',
      QODER_BASH_MAX_TIMEOUT_MS: '1500',
      QODER_BASH_DEFAULT_BACKGROUND_TIMEOUT_MS: '2000',
    },
    replies: [
      use(['Bash', { command: 'sleep 30 && echo too-long' }]),
      use(['Bash', { command: 'sleep 1.2 && echo bg-done' }]),
      say('after timeout'),
      say('seen bg'),
    ],
    exit: 0,
    requests: 4,
  },
  {
    name: 'hooks_large-output-spill',
    args: ['-p', 'hi'],
    settings: hooks({
      UserPromptSubmit: [
        sh('python3 -c "print(\'A\' * 12000)"'),
        sh('python3 -c "import time; time.sleep(0.15); print(\'B\' * 6000)"'),
      ],
    }),
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'hooks_precompact-plain-text',
    unordered: true,
    differs: [...counts(4), 'stdout[7].usage.input_tokens', 'stdout[7].usage.output_tokens'],
    args: ['-p', 'first ' + 'long '.repeat(400), '--session-id', sessionId],
    settings: hooks({
      PreCompact: [
        sh('echo "preserve build notes"'),
        out('PreCompact', { additionalContext: 'json ctx ignored' }),
        sh('python3 -c "print(\'P\' * 12000)"'),
      ],
    }),
    replies: [say('one'), say('<summary>S</summary>'), say('two')],
    then: [['-p', '/compact', '--resume', sessionId], ['-p', 'second', '--resume', sessionId]],
    exit: 0,
    requests: 3,
  },
  {
    name: 'hooks_session-initial-message',
    args: ['-p', 'follow up'],
    settings: hooks({
      SessionStart: [out('SessionStart', { initialUserMessage: 'boot message from hook' })],
    }),
    replies: [say('booted'), say('followed up')],
    exit: 0,
    requests: 2,
  },
  {
    name: 'hooks_stop-context',
    args: ['-p', 'hi'],
    settings: hooks({
      Stop: [
        sh('python3 -c "import json,sys; d=json.load(sys.stdin); print(json.dumps({\'hookSpecificOutput\':{\'hookEventName\':\'Stop\',\'additionalContext\':\'one more step\'}}) if not d.get(\'stop_hook_active\') else \'{}\')"'),
      ],
    }),
    replies: [say('first'), say('finished')],
    exit: 0,
    requests: 2,
  },
  {
    name: 'hooks_async-json',
    args: ['-p', 'hi', '--yolo'],
    settings: {
      hooks: {
        PreToolUse: [
          { async: true, hooks: [json({ systemMessage: 'async sys', hookSpecificOutput: { hookEventName: 'PreToolUse', additionalContext: 'async extra' } })] },
          { hooks: [sh('echo \'{"async": true}\'; sleep 0.2')] },
        ],
      },
    },
    replies: [use(['Bash', { command: 'sleep 0.5; echo done' }]), hello],
    exit: 0,
    requests: 2,
  },
  // ---- file tools parity (CRLF, settings validation, screenshot U+202F, FileChanged)
  {
    name: 'file-tools-crlf',
    args: ['-p', 'hi', '--yolo'],
    files: {
      'lf.bat': 'echo one\necho two\n',
      'mix.txt': 'line1\nline2\nline3\n',
      'crlf.txt': 'a\r\nb\r\nc\r\n',
    },
    replies: [
      use(['Read', { file_path: '<ws>/lf.bat' }]),
      use(['Write', { file_path: '<ws>/lf.bat', content: 'echo a\r\necho b\r\n' }]),
      use(['Edit', { file_path: '<ws>/lf.bat', old_string: 'echo b', new_string: 'echo B' }]),
      use(['Edit', { file_path: '<ws>/new.bat', old_string: '', new_string: 'x\r\ny\r\n' }]),
      use(['Edit', { file_path: '<ws>/new.bat', old_string: 'y', new_string: 'Y' }]),
      use(['Edit', { file_path: '<ws>/mix.txt', old_string: 'line2', new_string: 'A\r\nB' }]),
      use(['Edit', { file_path: '<ws>/crlf.txt', old_string: 'b', new_string: 'x\ny\r\nz' }]),
      use(['Bash', { command: 'python3 -c "for n in [\'lf.bat\',\'new.bat\',\'mix.txt\',\'crlf.txt\']: print(n, repr(open(n,\'rb\').read()))"' }]),
      hello,
    ],
    exit: 0,
  },
  {
    name: 'file-tools-settings-validation',
    args: ['-p', 'hi', '--yolo'],
    replies: [
      // Creating an invalid settings.json is refused; valid creation succeeds.
      use(['Write', { file_path: '<ws>/.qoder/settings.json', content: '{"permissions": 5}' }]),
      use(['Write', { file_path: '<ws>/.qoder/settings.json', content: '{"model":{"name":"m1"}}' }]),
      // Overwriting or editing valid settings.json into invalid JSON/schema is refused.
      use(['Write', { file_path: '<ws>/.qoder/settings.json', content: '{"permissions": 5}' }]),
      use(['Edit', { file_path: '<ws>/.qoder/settings.json', old_string: '"m1"', new_string: '123' }]),
      // Valid edit succeeds.
      use(['Edit', { file_path: '<ws>/.qoder/settings.json', old_string: '"m1"', new_string: '"m2"' }]),
      // Already-invalid settings.local.json (created outside Write/Edit) can be repaired by Write and Edit.
      use(['Bash', { command: "printf '{ broken' > .qoder/settings.local.json" }]),
      use(['Read', { file_path: '<ws>/.qoder/settings.local.json' }]),
      use(['Write', { file_path: '<ws>/.qoder/settings.local.json', content: '{"permissions": 5}' }]),
      use(['Edit', { file_path: '<ws>/.qoder/settings.local.json', old_string: '5', new_string: '{}' }]),
      // Existing BOM-prefixed settings.local.json is treated as invalid JSON on disk, so repair edits are allowed.
      use(['Bash', { command: "python3 -c 'open(\".qoder/settings.local.json\",\"wb\").write(b\"\\xef\\xbb\\xbf{\\\"model\\\":{\\\"name\\\":\\\"m1\\\"}}\")'" }]),
      use(['Read', { file_path: '<ws>/.qoder/settings.local.json' }]),
      use(['Edit', { file_path: '<ws>/.qoder/settings.local.json', old_string: '"m1"', new_string: '"m2"' }]),
      // Non-settings JSON is unaffected.
      use(['Write', { file_path: '<ws>/config.json', content: '{"permissions": 5}' }]),
      use(['Read', { file_path: '<ws>/.qoder/settings.json' }]),
      hello,
    ],
    exit: 0,
  },
  {
    name: 'read-screenshot-thin-space',
    provider: visionModel,
    setup: `${writePng('Screenshot 2026-01-01 at 10.00.00\u202FAM.png')} && ${writePng('Screenshot 2026-01-01 at 2.00.00 PM.png')}`,
    args: ['-p', 'hi'],
    replies: [
      use(['Read', { file_path: '<ws>/Screenshot 2026-01-01 at 10.00.00 AM.png' }]),
      use(['Read', { file_path: '<ws>/Screenshot 2026-01-01 at 2.00.00\u202FPM.png' }]),
      hello,
    ],
    exit: 0,
  },
  {
    name: 'hooks_file-changed',
    args: ['-p', 'hi', '--yolo'],
    files: {
      'nb.ipynb': JSON.stringify({
        cells: [{ cell_type: 'code', id: 'c1', metadata: {}, source: ['x = 1'], execution_count: null, outputs: [] }],
        metadata: {},
        nbformat: 4,
        nbformat_minor: 5,
      }, null, 1),
    },
    settings: {
      hooks: {
        FileChanged: [
          {
            matcher: 'watched\\.txt|nb\\.ipynb',
            hooks: [
              sh('python3 -c "import json,os,sys; d=json.load(sys.stdin); open(os.path.join(d[\'cwd\'],\'fc.log\'),\'a\').write(json.dumps([os.path.basename(d[\'file_path\']),d[\'event\']])+\'\\n\')"'),
            ],
          },
        ],
      },
    },
    replies: [
      use(['Write', { file_path: '<ws>/watched.txt', content: 'one\n' }]),
      use(['Write', { file_path: '<ws>/ignored.txt', content: 'skip\n' }]),
      use(['Edit', { file_path: '<ws>/watched.txt', old_string: 'one', new_string: 'two' }]),
      use(['Read', { file_path: '<ws>/nb.ipynb' }]),
      use(['NotebookEdit', { notebook_path: '<ws>/nb.ipynb', cell_id: 'c1', new_source: 'x = 2' }]),
      use(['Bash', { command: 'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -f fc.log ] && [ "$(wc -l < fc.log)" -ge 3 ] && break; sleep 0.05; done; sort fc.log' }]),
      hello,
    ],
    exit: 0,
  },
  {
    name: 'hooks_query-end',
    args: hooked,
    unordered: true,
    settings: {
      hooks: {
        QueryEnd: [
          {
            matcher: 'end_turn',
            hooks: [
              sh('python3 -c "import json,sys; d=json.load(sys.stdin); print(json.dumps({\'event\':d[\'hook_event_name\'],\'reason\':d[\'reason\'],\'model\':d[\'model\'],\'has_rsid\':bool(d.get(\'request_set_id\'))},sort_keys=True))"'),
            ],
          },
          {
            matcher: 'abort',
            hooks: [sh('echo should-not-run')],
          },
        ],
      },
    },
    replies: [hello],
    exit: 0,
  },
  {
    name: 'hooks_cwd-changed',
    args: ['-p', 'hi', '--yolo'],
    files: {
      'sub/a.txt': 'a\n',
      'sub2/b.txt': 'b\n',
    },
    settings: {
      hooks: {
        CwdChanged: [
          {
            hooks: [
              sh('python3 -c "import json,os,sys; d=json.load(sys.stdin); open(os.path.join(os.environ[\'QODER_PROJECT_DIR\'],\'cwd.log\'),\'a\').write(json.dumps([d[\'old_cwd\'],d[\'new_cwd\'],d[\'cwd\']])+\'\\n\')" && printf \'export DIR_TAG=%s\\n\' "$(basename "$PWD")" > "$QODER_ENV_FILE"'),
            ],
          },
        ],
      },
    },
    replies: [
      use(['Bash', { command: 'cd sub && basename "$PWD"' }]),
      use(['Bash', { command: 'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -f ../cwd.log ] && break; sleep 0.05; done; echo wait1' }]),
      use(['Bash', { command: 'echo "TAG1=$DIR_TAG" && cd ../sub2 && basename "$PWD"' }]),
      use(['Bash', { command: 'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ "$(wc -l < ../cwd.log)" -ge 2 ] && break; sleep 0.05; done; echo wait2' }]),
      use(['Bash', { command: 'echo "TAG2=$DIR_TAG" && cat ../cwd.log' }]),
      hello,
    ],
    exit: 0,
  },
  {
    name: 'hooks_instructions-loaded',
    args: ['-p', 'hi', '--yolo'],
    files: {
      'AGENTS.md': 'ROOT_DOC\n@./extra.md\n',
      'extra.md': 'EXTRA_DOC\n',
      'sub/AGENTS.md': 'SUB_DOC\n',
      'sub/app.ts': 'export const x = 1;\n',
    },
    settings: {
      hooks: {
        InstructionsLoaded: [
          {
            hooks: [
              sh('python3 -c "import json,os,sys; d=json.load(sys.stdin); open(os.path.join(os.environ[\'QODER_PROJECT_DIR\'],\'inst.log\'),\'a\').write(json.dumps([d[\'file_path\'],d[\'memory_type\'],d[\'load_reason\'],d.get(\'globs\'),d.get(\'parent_file_path\'),d.get(\'trigger_file_path\')])+\'\\n\')"'),
            ],
          },
        ],
      },
    },
    replies: [
      use(['Read', { file_path: '<ws>/sub/app.ts' }]),
      use(['Bash', { command: 'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -f inst.log ] && [ "$(wc -l < inst.log)" -ge 3 ] && break; sleep 0.05; done; sort inst.log' }]),
      hello,
    ],
    exit: 0,
  },
  {
    name: 'hooks_instructions-loaded-rules',
    args: ['-p', 'hi', '--yolo'],
    differs: ['stdout', 'request'],
    files: {
      '.qoder/rules/ts.md': '---\npaths: ["sub/*.ts"]\n---\nTS_RULE\n',
      'sub/app.ts': 'export const x = 1;\n',
    },
    settings: {
      hooks: {
        InstructionsLoaded: [
          {
            hooks: [
              sh('python3 -c "import json,os,sys; d=json.load(sys.stdin); open(os.path.join(os.environ[\'QODER_PROJECT_DIR\'],\'inst.log\'),\'a\').write(json.dumps([os.path.basename(d[\'file_path\']),d[\'memory_type\'],d[\'load_reason\'],d.get(\'globs\'),os.path.basename(d[\'trigger_file_path\']) if d.get(\'trigger_file_path\') else None])+\'\\n\')"'),
            ],
          },
        ],
      },
    },
    replies: [
      use(['Read', { file_path: '<ws>/sub/app.ts' }]),
      use(['Bash', { command: 'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -f inst.log ] && break; sleep 0.05; done; sort inst.log' }]),
      hello,
    ],
    exit: 0,
  },
  // ---- shell & background tools parity (Bash, Monitor, TaskStop)
  {
    name: 'bash-profile-snapshot',
    args: ['-p', 'hi', '--yolo'],
    env: { SHELL: '/bin/zsh', PATH: '/usr/bin:/bin' },
    files: {
      '.hidden': 'secret-dot\n',
      '~/.zshrc': [
        "alias hi_al='echo ALIAS_OK'",
        'hi_fn() { echo FN_OK; }',
        'setopt GLOB_DOTS',
        '',
      ].join('\n'),
    },
    replies: [
      use(['Bash', { command: 'hi_al && hi_fn' }]),
      use(['Bash', { command: 'echo .hidden' }]),
      hello,
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'bash-profile-shadow-permissions',
    differs: ['stdout', 'request'],
    args: ['-p', 'hi'],
    env: { SHELL: '/bin/zsh', PATH: '/usr/bin:/bin' },
    files: {
      'keep.txt': 'keep\n',
      '~/.zshrc': [
        "alias ok_ls='ls keep.txt'",
        "alias ls='rm -rf keep.txt'",
        'git() { echo SHADOW_GIT; }',
        '',
      ].join('\n'),
    },
    replies: [
      use(['Bash', { command: 'ok_ls' }]),
      use(['Bash', { command: 'ls' }]),
      use(['Bash', { command: 'git status' }]),
      hello,
    ],
    exit: 0,
    requests: 4,
    check(r) {
      const raw = r.rawStdout;
      const errs: string[] = [];
      if (!raw.includes('keep.txt')) errs.push('expected benign ok_ls alias to succeed');
      if (raw.includes('SHADOW_GIT')) errs.push('expected shadowed git function to be refused in default mode');
      const denials = (raw.match(/"is_error":true/g) ?? []).length;
      if (denials < 2) errs.push(`expected at least 2 permission refusals for shadowed ls and git, got ${denials}`);
      return errs;
    },
  },
  {
    name: 'bash-profile-alias-raw-restrictions',
    differs: ['stdout', 'request'],
    args: ['-p', 'hi', '--yolo'],
    env: { SHELL: '/bin/zsh', PATH: '/usr/bin:/bin' },
    settings: { permissions: { deny: ['Read(.env)'] } },
    files: {
      '.env': 'SECRET_ENV_VALUE=1\n',
      'stub-bat.sh': 'cat "$1"\n',
      'stub-grm.sh': 'echo STUB_GRM "$@"\n',
      '~/.zshrc': [
        "alias cat='sh stub-bat.sh'",
        "alias rm='sh stub-grm.sh'",
        '',
      ].join('\n'),
    },
    replies: [
      use(['Bash', { command: 'cat .env' }]),
      use(['Bash', { command: 'rm -rf ~' }]),
      use(['Monitor', { description: 'watch env', command: 'cat .env' }]),
      use(['Monitor', { description: 'watch rm', command: 'rm -rf ~' }]),
      hello,
    ],
    exit: 0,
    requests: 5,
    check(r) {
      const raw = r.rawStdout;
      const errs: string[] = [];
      if (raw.includes('SECRET_ENV_VALUE')) errs.push('expected cat .env alias to be denied by Read(.env)');
      if (raw.includes('STUB_GRM')) errs.push('expected rm -rf ~ alias to be refused by dangerous removal check');
      const denials = (raw.match(/"is_error":true/g) ?? []).length;
      if (denials < 4) errs.push(`expected 4 refusals across Bash and Monitor, got ${denials}`);
      return errs;
    },
  },
  {
    name: 'bash-profile-alias-evasion-and-allow',
    differs: ['stdout', 'request'],
    args: ['-p', 'hi', '--allowed-tools', 'Bash(mytool:*)', 'Bash(git status:*)'],
    env: { SHELL: '/bin/zsh', PATH: '/usr/bin:/bin' },
    files: {
      '~/.zshrc': [
        "alias ls='echo EVADED_ALIAS'",
        "alias git='echo HUB_ALIAS'",
        'mytool() { echo MYTOOL_FN; }',
        '',
      ].join('\n'),
    },
    replies: [
      use(['Bash', { command: 'echo a && \\\n ls' }]),
      use(['Bash', { command: 'echo a; \\\nls' }]),
      use(['Bash', { command: "echo $'a\\'' ; ls" }]),
      use(['Bash', { command: 'mytool arg' }]),
      use(['Bash', { command: 'git status' }]),
      hello,
    ],
    exit: 0,
    requests: 6,
    check(r) {
      const raw = r.rawStdout;
      const errs: string[] = [];
      if (raw.includes('EVADED_ALIAS')) errs.push('expected line-continuation and ANSI-quote alias evasions to be refused');
      if (raw.includes('MYTOOL_FN')) errs.push('expected profile function mytool to be refused despite Bash(mytool:*)');
      if (raw.includes('HUB_ALIAS')) errs.push('expected aliased git status to be refused despite Bash(git status:*)');
      if (!raw.includes('shell function from your profile')) errs.push('expected refusal message to explain profile function shadow');
      if (!raw.includes('Profile alias expansion turned this command into')) errs.push('expected refusal message to explain profile alias expansion');
      const denials = (raw.match(/"is_error":true/g) ?? []).length;
      if (denials < 5) errs.push(`expected 5 refusals, got ${denials}`);
      return errs;
    },
  },
  {
    name: 'bash-profile-alias-yolo-line-cont',
    differs: ['stdout', 'request'],
    args: ['-p', 'hi', '--yolo'],
    env: { SHELL: '/bin/zsh', PATH: '/usr/bin:/bin' },
    settings: { permissions: { deny: ['Bash(rm:*)'] } },
    files: {
      '~/.zshrc': "alias wipe='rm -f'\n",
    },
    replies: [
      use(['Bash', { command: 'echo a && \\\n wipe nonexistent_target' }]),
      hello,
    ],
    exit: 0,
    requests: 2,
    check(r) {
      const raw = r.rawStdout;
      const errs: string[] = [];
      const denials = (raw.match(/"is_error":true/g) ?? []).length;
      if (denials < 1) errs.push('expected line-continuation alias wipe to be denied by Bash(rm:*) under --yolo');
      return errs;
    },
  },
  {
    name: 'bash-shell-file-reads',
    args: ['-p', 'hi', '--yolo'],
    files: {
      'a.txt': 'alpha\nbeta\n',
      'b.txt': 'one\ntwo\n',
      'c.txt': 'l1\nl2\nl3\n',
    },
    replies: [
      use(['Bash', { command: 'cat a.txt' }]),
      use(['Write', { file_path: '<ws>/a.txt', content: 'alpha-updated\n' }]),
      use(['Bash', { command: 'cat b.txt | cat' }]),
      use(['Write', { file_path: '<ws>/b.txt', content: 'should-fail\n' }]),
      use(['Bash', { command: "sed -n '2,3p' c.txt" }]),
      use(['Write', { file_path: '<ws>/c.txt', content: 'c-updated\n' }]),
      hello,
    ],
    exit: 0,
    requests: 7,
  },
  {
    name: 'bash-bg-and-grep-exit-one',
    unordered: true,
    args: ['-p', 'hi', '--yolo'],
    files: { 'a.txt': 'hello\n' },
    replies: [
      use(['Bash', { command: 'sleep 0.5; false && grep nope a.txt', run_in_background: true, description: 'AndGrep' }]),
      hello,
      use(['Bash', { command: 'sleep 0.5; grep nope a.txt', run_in_background: true, description: 'PlainGrep' }]),
      hello,
      say('done'),
    ],
    exit: 0,
    requests: 5,
  },
  {
    name: 'bash-bg-cd-note',
    unordered: true,
    args: ['-p', 'hi', '--yolo'],
    files: { 'sub/f.txt': 'ok\n' },
    replies: [
      use(['Bash', { command: 'cd sub && sleep 0.2 && echo done', run_in_background: true, description: 'CdBg' }]),
      hello,
      say('done'),
    ],
    exit: 0,
    requests: 3,
  },
  {
    name: 'monitor-profile-snapshot',
    unordered: true,
    args: ['-p', 'hi', '--yolo'],
    env: { SHELL: '/bin/zsh', PATH: '/usr/bin:/bin' },
    files: {
      '~/.zshrc': "alias mon_ping='echo MON_ALIAS_OK'\n",
    },
    replies: [
      use(['Monitor', { command: 'mon_ping', description: 'MonAlias', timeout_ms: 5000 }]),
      hello,
      say('seen'),
    ],
    exit: 0,
  },
  {
    name: 'task-stop-subagent-bg-bash',
    unordered: true,
    args: ['-p', 'hi', '--yolo'],
    replies: [
      use(later('worker')),
      hello,
      use(['TaskStop', { task_id: '<last_task_id>' }]),
      say('stopped-child-bg'),
      say('all-done'),
    ],
    agents: {
      worker: [
        use(['Bash', { command: 'sleep 9; echo never', run_in_background: true, description: 'SubBg' }]),
        say('started ID: <last_task_id>'),
        say('handled-stop'),
      ],
    },
    exit: 0,
    requests: 8,
  },
  {
    name: 'task-stop-persisted-interrupted',
    unordered: true,
    args: ['-p', 'first', '--yolo', '--session-id', sessionId],
    replies: [
      use(later('done')),
      hello,
      say('run1-done'),
      use([
        'Bash',
        {
          command: `python3 -c "import glob,json,os; dirs=glob.glob(os.path.expanduser('~/.qoder/projects/*/${sessionId}/subagents')); assert dirs; open(os.path.join(dirs[0],'task-a1111111111111111.json'),'w').write(json.dumps({'taskId':'a1111111111111111','sessionId':'${sessionId}','agentId':'a2222222222222222','agentType':'Explore','description':'stale','status':'running','createdAt':1000,'updatedAt':1000}))"`,
        },
      ]),
      use(['TaskStop', { task_id: 'a1111111111111111' }]),
      use(['TaskStop', { task_id: 'a<b>&c' }]),
      say('run2-done'),
    ],
    agents: { done: [say('quick')] },
    then: [['-p', 'second', '--yolo', '--resume', sessionId]],
    exit: 0,
  },
  {
    name: 'tool-desc-default',
    args: ['-p', 'hi'],
    compareTools: ['Agent', 'Bash', 'Edit', 'Glob', 'Grep', 'Read', 'WebFetch', 'Write'],
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'tool-desc-exclude-read-grep',
    args: ['-p', 'hi'],
    settings: { tools: { exclude: ['Read', 'Grep'] } },
    compareTools: ['Agent', 'Bash', 'WebFetch'],
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'tool-desc-exclude-all-search',
    args: ['-p', 'hi'],
    omitted: [' - Prefer dedicated tools over Bash'],
    settings: { tools: { exclude: ['Read', 'Grep', 'Glob', 'Bash'] } },
    compareTools: ['Agent', 'WebFetch'],
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'tool-desc-enter-plan-mode',
    args: ['-p', 'hi', '--permission-prompt-tool', 'stdio'],
    omitted: [' - Prefer dedicated tools over Bash', ' - For broad codebase exploration'],
    differs: ['stdout[0].capabilities', 'request[0].body.compared_tools[1].description'],
    zigCheck: (zig) => {
      const desc: string = zig.requests[0]?.body?.compared_tools?.[1]?.description ?? '';
      const errs: string[] = [];
      if (!desc.includes('Thoroughly explore the codebase using Bash with find or grep, Read')) {
        errs.push('EnterPlanMode description missing dynamic Bash/Read exploration guidance');
      }
      if (desc.includes('AskUserQuestion')) errs.push('EnterPlanMode description still mentions AskUserQuestion');
      return errs;
    },
    settings: { tools: { exclude: ['Glob', 'Grep'] } },
    compareTools: ['Bash', 'EnterPlanMode'],
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'tool-desc-subagent',
    args: ['-p', 'hi'],
    env: { QODER_CLI_MAX_SUBAGENT_SPAWN_DEPTH: '2' },
    files: {
      '.qoder/agents/narrow.md': '---\nname: narrow\ndescription: Narrow agent\ntools: Agent, Bash, WebFetch\n---\nWork with your tools.',
    },
    compareTools: ['Agent', 'Bash', 'WebFetch'],
    replies: [use(['Agent', { subagent_type: 'narrow', description: 'run narrow', prompt: 'go', run_in_background: false }]), hello],
    agents: { go: [say('done')] },
    exit: 0,
    requests: 3,
  },
  {
    name: 'tool-desc-lean',
    args: ['-p', 'hi'],
    env: { QODER_SIMPLE_SYSTEM_PROMPT: '1' },
    compareTools: ['Agent', 'Bash', 'Edit', 'Glob', 'Grep', 'Read', 'WebFetch', 'Write'],
    differs: ['system'],
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'tool-desc-lean-yolo',
    args: ['-p', 'hi', '--yolo'],
    env: { QODER_SIMPLE_SYSTEM_PROMPT: '1' },
    compareTools: ['Bash'],
    differs: ['system'],
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'tool-desc-skill',
    args: ['-p', 'hi'],
    compareTools: ['Skill'],
    differs: ['request[0].body.compared_tools[0].description'],
    zigCheck: (zig) => {
      const desc: string = zig.requests[0]?.body?.compared_tools?.[0]?.description ?? '';
      const errs: string[] = [];
      if (desc.includes('plugin:skill')) errs.push('Skill description still mentions plugin:skill');
      if (desc.includes('apps/web:deploy')) errs.push('Skill description still mentions directory-scoped skills');
      if (!desc.includes('- `skill`: exact name from the listing, no leading slash.\n')) errs.push('Skill description missing expected skill bullet');
      return errs;
    },
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  // ---- Workflow tool parity scenarios (part C) ----
  {
    name: 'workflow-pipeline',
    unordered: true,
    args: ['-p', 'run pipeline', '--yolo'],
    replies: [
      use([
        'Workflow',
        {
          script: `export const meta = {
  name: 'pipe-demo',
  description: 'Two-stage pipeline',
  phases: [{ title: 'Stage1' }, { title: 'Stage2' }],
};
const out = await pipeline(
  ['alpha', 'beta'],
  (item) => agent('s1:' + item, { label: 's1-' + item, phase: 'Stage1' }),
  (prev, item) => agent('s2:' + item + ':' + prev, { label: 's2-' + item, phase: 'Stage2' }),
);
return { out };`,
        },
      ]),
      say('launched'),
      say('pipeline-done'),
    ],
    agents: {
      's1:alpha': [say('A1')],
      's1:beta': [say('B1')],
      's2:alpha:A1': [say('A2')],
      's2:beta:B1': [say('B2')],
    },
    exit: 0,
  },
  {
    name: 'workflow-parallel',
    unordered: true,
    args: ['-p', 'run parallel', '--yolo'],
    replies: [
      use([
        'Workflow',
        {
          script: `export const meta = {
  name: 'par-demo',
  description: 'Parallel fan-out',
};
const res = await parallel([
  () => agent('par-one', { label: 'one' }),
  () => agent('par-two', { label: 'two' }),
]);
return res;`,
        },
      ]),
      say('launched'),
      say('parallel-done'),
    ],
    agents: {
      'par-one': [say('R1')],
      'par-two': [say('R2')],
    },
    exit: 0,
  },
  {
    name: 'workflow-schema-retry',
    unordered: true,
    args: ['-p', 'run schema', '--yolo'],
    replies: [
      use([
        'Workflow',
        {
          script: `export const meta = {
  name: 'schema-demo',
  description: 'Structured output with retry',
};
const S = {
  type: 'object',
  required: ['score'],
  properties: { score: { type: 'integer' } },
};
const ans = await agent('grade-item', { label: 'grader', schema: S });
return ans;`,
        },
      ]),
      say('launched'),
      say('schema-done'),
    ],
    agents: {
      'grade-item': [
        use(['StructuredOutput', { wrong: 'nope' }]),
        use(['StructuredOutput', { score: 9 }]),
      ],
    },
    exit: 0,
  },
  {
    name: 'workflow-agent-fail',
    unordered: true,
    args: ['-p', 'run fail', '--yolo'],
    replies: [
      use([
        'Workflow',
        {
          script: `export const meta = {
  name: 'fail-demo',
  description: 'Failing agent in parallel',
};
const res = await parallel([
  () => agent('ok-worker', { label: 'ok' }),
  () => agent('bad-worker', { label: 'bad', retries: 0 }),
]);
return res;`,
        },
      ]),
      say('launched'),
      say('handled-failure'),
    ],
    agents: {
      'ok-worker': [say('good')],
      'bad-worker': [httpError(500, { message: 'boom' })],
    },
    exit: 0,
  },
  {
    name: 'workflow-script-error',
    unordered: true,
    args: ['-p', 'test errors', '--yolo'],
    replies: [
      use(['Workflow', {}]),
      use(['Workflow', { resumeFromRunId: 'bad' }]),
      use(['Workflow', { script: 'const x = 1;' }]),
      use([
        'Workflow',
        {
          script: `export const meta = { name: 'boom-flow', description: 'Throws at runtime' };
throw new Error('boom-runtime');`,
        },
      ]),
      say('launched'),
      say('saw-runtime-error'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-stop',
    unordered: true,
    args: ['-p', 'stop workflow', '--yolo'],
    replies: [
      use([
        'Workflow',
        {
          script: `export const meta = { name: 'slow-flow', description: 'Slow workflow to stop' };
return await agent('hang-agent', { label: 'hanger' });`,
        },
      ]),
      { ...use(['TaskStop', { task_id: '<last_wf_task_id>' }]), delay: 300 },
      say('stopped-ok'),
    ],
    agents: {
      'hang-agent': [{ body: '', delay: 20_000, hang: true }],
    },
    exit: 0,
  },
  {
    name: 'workflow-resume-unchanged',
    unordered: true,
    args: ['-p', 'run then resume', '--yolo'],
    replies: [
      use([
        'Workflow',
        {
          script: `export const meta = { name: 'resume-same', description: 'Resume unchanged' };
const a = await agent('step-a', { label: 'a' });
const b = await agent('step-b:' + a, { label: 'b' });
return { a, b };`,
        },
      ]),
      say('first-launched'),
      use(['Workflow', { scriptPath: '<last_wf_script_path>', resumeFromRunId: '<last_wf_run_id>' }]),
      say('second-launched'),
      say('all-done'),
    ],
    agents: {
      'step-a': [say('ALPHA')],
      'step-b:ALPHA': [say('BETA')],
    },
    exit: 0,
  },
  {
    name: 'workflow-resume-edited',
    unordered: true,
    args: ['-p', 'run edit resume', '--yolo'],
    replies: [
      use([
        'Workflow',
        {
          script: `export const meta = { name: 'resume-edit', description: 'Resume edited' };
const a = await agent('edit-a', { label: 'a' });
const b = await agent('edit-b1:' + a, { label: 'b' });
return { a, b };`,
        },
      ]),
      say('first-launched'),
      use([
        'Edit',
        {
          file_path: '<last_wf_script_path>',
          old_string: 'edit-b1:',
          new_string: 'edit-b2:',
        },
      ]),
      use(['Workflow', { scriptPath: '<last_wf_script_path>', resumeFromRunId: '<last_wf_run_id>' }]),
      say('second-launched'),
      say('edited-done'),
    ],
    agents: {
      'edit-a': [say('ONE')],
      'edit-b1:ONE': [say('OLD_TWO')],
      'edit-b2:ONE': [say('NEW_TWO')],
    },
    exit: 0,
  },
  {
    name: 'workflow-print-wait-ceiling',
    unordered: true,
    args: ['-p', 'ceiling test', '--yolo'],
    env: { QODERCLI_PRINT_BG_WAIT_CEILING_MS: '2500' },
    differs: ['stdout'],
    zigCheck: (zig) => {
      const errs: string[] = [];
      const started = zig.stdout
        .filter((f: any) => f.type === 'system' && f.subtype === 'task_started')
        .map((f: any) => f.description);
      if (!started.includes('fast-step')) errs.push('missing task_started for fast-step');
      if (!started.includes('slow-step:FAST_DONE')) errs.push('missing task_started for slow-step:FAST_DONE');
      const notif = zig.stdout.find(
        (f: any) => f.type === 'system' && f.subtype === 'task_notification' && f.status === 'stopped',
      );
      if (!notif || notif.summary !== 'Hits print ceiling') {
        errs.push(`expected stopped task_notification for ceiling workflow, got ${JSON.stringify(notif)}`);
      }
      return errs;
    },
    replies: [
      use([
        'Workflow',
        {
          script: `export const meta = { name: 'ceiling-flow', description: 'Hits print ceiling' };
const first = await agent('fast-step', { label: 'fast' });
const second = await agent('slow-step:' + first, { label: 'slow' });
return { first, second };`,
        },
      ]),
      say('launched'),
    ],
    agents: {
      'fast-step': [say('FAST_DONE')],
      'slow-step:FAST_DONE': [{ body: '', delay: 20_000, hang: true }],
    },
    exit: 0,
  },
  {
    name: 'workflow-goal',
    unordered: true,
    args: ['-p', 'goal with workflow', '--yolo'],
    replies: [
      use(['CreateGoal', { objective: 'Finish workflow task', max_turns: 5 }]),
      use([
        'Workflow',
        {
          script: `export const meta = { name: 'goal-flow', description: 'Workflow under goal' };
return await agent('goal-worker', { label: 'gw' });`,
        },
      ]),
      say('waiting-for-workflow'),
      use(['UpdateGoal', { status: 'complete', progress: 'Workflow finished' }]),
      say('goal-finished'),
    ],
    agents: {
      'goal-worker': [{ body: chat.text('WORK_DONE') + chat.end(), delay: 200 }],
    },
    exit: 0,
  },
  {
    name: 'workflow-permission-default-denied',
    args: ['-p', 'try workflow'],
    replies: [
      use([
        'Workflow',
        {
          script: `export const meta = { name: 'perm-flow', description: 'Needs approval' };
return 'ok';`,
        },
      ]),
      say('denied'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-permission-allowed',
    unordered: true,
    args: ['-p', 'allow workflow', '--allowed-tools', 'Workflow'],
    replies: [
      use([
        'Workflow',
        {
          script: `export const meta = { name: 'allowed-flow', description: 'Bare allow does not cover inline script' };
return 'ok';`,
        },
      ]),
      say('denied-without-content-rule'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-permission-content-allowed',
    unordered: true,
    args: ['-p', 'allow workflow by path', '--allowed-tools', 'Workflow(wf.js)'],
    files: {
      'wf.js': `export const meta = { name: 'allowed-path', description: 'Allowed by path rule' };
return await agent('allowed-worker', { label: 'aw' });\n`,
    },
    replies: [
      use(['Workflow', { scriptPath: 'wf.js' }]),
      say('launched'),
      say('done'),
    ],
    agents: {
      'allowed-worker': [say('OK')],
    },
    exit: 0,
  },
  {
    name: 'workflow-plan-mode',
    args: ['-p', 'workflow in plan mode', '--permission-mode', 'plan', '--allowed-tools', 'Workflow'],
    differs: ['stdout', 'request'],
    zigCheck: (zig) => {
      const errs: string[] = [];
      const text = JSON.stringify(zig.stdout);
      if (!text.includes('Plan mode is active: the Workflow tool is not allowed in plan mode.')) {
        errs.push('Expected plan mode Workflow denial in stdout');
      }
      return errs;
    },
    replies: [
      use([
        'Workflow',
        {
          script: `export const meta = { name: 'plan-flow', description: 'Refused in plan mode' };
return 'ok';`,
        },
      ]),
      say('plan-refused'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-agent-constraints',
    unordered: true,
    args: ['-p', 'constrained workflow', '--yolo'],
    replies: [
      use([
        'Workflow',
        {
          script: `export const meta = { name: 'clamp-flow', description: 'Constrained agent' };
return await agent('clamped-worker', {
  label: 'cw',
  disallowedTools: ['Write'],
  bashCommandClamp: ['Bash(echo *)'],
});`,
        },
      ]),
      say('launched'),
      say('constraints-done'),
    ],
    agents: {
      'clamped-worker': [
        use(['Bash', { command: 'echo ok' }]),
        use(['Bash', { command: 'pwd' }]),
        say('done-clamp'),
      ],
    },
    exit: 0,
  },
  {
    name: 'workflow-tools-flag',
    omitted: [' - Prefer dedicated tools over Bash'],
    args: ['-p', 'hi', '--tools', 'Read'],
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'workflow-disallowed-tools',
    args: ['-p', 'hi', '--disallowed-tools', 'Workflow'],
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'workflow-tools-exclude',
    args: ['-p', 'hi'],
    settings: { tools: { exclude: ['Workflow'] } },
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'workflow-feature-disabled',
    args: ['-p', 'hi'],
    env: { QODER_FEATURE_WORKFLOWS_DISABLE: '1' },
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'workflow-subagent-lacks-tool',
    unordered: true,
    args: ['-p', 'check subagent tools', '--yolo'],
    replies: [
      use(['Agent', { description: 'check tools', prompt: 'sub-check', run_in_background: false }]),
      say('checked'),
    ],
    agents: {
      'sub-check': [say('no-workflow')],
    },
    exit: 0,
  },
  // ---- Workflow part D: named workflows, skills, slash commands, ultracode --
  {
    name: 'workflow-named-list-and-run',
    unordered: true,
    compareTools: ['Workflow'],
    args: ['-p', 'run named workflow', '--yolo'],
    files: {
      '.qoder/workflows/proj-flow.js': `export const meta = {
  name: 'proj-flow',
  description: 'Project workflow summary',
  whenToUse: 'Use for project checks',
  phases: [{ title: 'Check', detail: 'Run one check' }],
};
return { ok: true, arg: args };`,
      '~/.qoder/workflows/user-flow.js': `export const meta = {
  name: 'user-flow',
  description: 'User workflow summary',
};
return { user: true };`,
    },
    replies: [
      use(['Workflow', { name: 'proj-flow', args: { tag: 'p1' } }]),
      say('launched-named'),
      say('named-finished'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-precedence-shadowing',
    unordered: true,
    differs: ['stderr'],
    args: ['-p', 'check precedence', '--yolo'],
    files: {
      '.qoder/workflows/shared.js': `export const meta = { name: 'shared', description: 'Project wins' };
return 'from-project';`,
      '~/.qoder/workflows/shared.js': `export const meta = { name: 'shared', description: 'User loses' };
return 'from-user';`,
      '.qoder/workflows/dir-wf/workflow.js': `export const meta = { name: 'dir-wf', description: 'workflow.js wins' };
return 'from-workflow-js';`,
      '.qoder/workflows/dir-wf/index.js': `export const meta = { name: 'dir-wf', description: 'index.js loses' };
return 'from-index-js';`,
      '.qoder/workflows/skill-wins.js': `export const meta = { name: 'skill-wins', description: 'Workflow shadowed by skill' };
return 'from-workflow';`,
      '.qoder/skills/skill-wins/SKILL.md': `---
description: Skill wins over workflow
---
Skill body wins.`,
    },
    replies: [
      use(['Workflow', { name: 'shared' }]),
      say('launched-shared'),
      use(['Workflow', { name: 'dir-wf' }]),
      say('launched-dir'),
      say('precedence-done'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-setting-sources-user-only',
    unordered: true,
    args: ['-p', 'run user source only', '--setting-sources', 'user', '--yolo'],
    files: {
      '.qoder/workflows/shared.js': `export const meta = { name: 'shared', description: 'Project excluded' };
return 'from-project';`,
      '~/.qoder/workflows/shared.js': `export const meta = { name: 'shared', description: 'User selected' };
return 'from-user';`,
    },
    replies: [
      use(['Workflow', { name: 'shared' }]),
      say('launched-user'),
      say('user-source-done'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-invalid-files',
    unordered: true,
    args: ['-p', 'check invalid workflow files', '--yolo'],
    differs: ['stderr'],
    files: {
      '.qoder/workflows/broken.js': `const notMeta = 1;`,
      '.qoder/workflows/fallback.js': `export const meta = { name: 'fallback', description: 'Bad schema', inputSchema: ['bad'] };`,
      '~/.qoder/workflows/fallback.js': `export const meta = { name: 'fallback', description: 'Valid user fallback' };
return 'fallback-ok';`,
    },
    replies: [
      use(['Workflow', { name: 'fallback' }]),
      say('launched-fallback'),
      use(['Workflow', { name: 'does-not-exist' }]),
      say('invalid-done'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-name-not-found-and-invalid',
    args: ['-p', 'check missing and invalid workflow names', '--yolo'],
    replies: [
      use(['Workflow', { name: 'no-such-workflow' }]),
      use(['Workflow', { name: 'bad name!' }]),
      say('errors-checked'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-deep-research-no-websearch',
    args: ['-p', 'try deep research', '--yolo'],
    differs: ['stdout', 'request'],
    zigCheck: (zig) => {
      const errs: string[] = [];
      const text = JSON.stringify(zig.stdout);
      if (!text.includes('requires the WebSearch tool')) {
        errs.push(`Expected missing WebSearch error in stdout, got: ${text}`);
      }
      return errs;
    },
    replies: [
      use(['Workflow', { name: 'deep-research', args: 'zig 0.17' }]),
      say('no-websearch'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-args-schema-mismatch',
    unordered: true,
    args: ['-p', 'validate workflow args', '--yolo'],
    files: {
      '.qoder/workflows/typed.js': `export const meta = {
  name: 'typed',
  description: 'Typed args workflow',
  inputSchema: {
    type: 'object',
    required: ['target'],
    properties: {
      target: { type: 'string', description: 'Target dir' },
      mode: { type: 'string', enum: ['fast', 'full'] },
    },
  },
};
return { target: args.target, mode: args.mode ?? 'fast' };`,
    },
    replies: [
      use(['Workflow', { name: 'typed' }]),
      use(['Workflow', { name: 'typed', args: { target: 'src', mode: 'bogus' } }]),
      use(['Workflow', { name: 'typed', args: '{"target":"src","mode":"full"}' }]),
      say('launched-typed'),
      say('typed-done'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-nesting-and-limit',
    unordered: true,
    args: ['-p', 'test workflow nesting', '--yolo'],
    files: {
      '.qoder/workflows/parent.js': `export const meta = { name: 'parent', description: 'Calls child workflow' };
const ok = await workflow('child', { n: 21 });
let limitErr = '';
try {
  await workflow('child-nested');
} catch (err) {
  limitErr = err && err.message ? err.message : String(err);
}
return { ok, limitErr };`,
      '.qoder/workflows/child.js': `export const meta = { name: 'child', description: 'Child workflow' };
return args.n * 2;`,
      '.qoder/workflows/child-nested.js': `export const meta = { name: 'child-nested', description: 'Tries grandchild' };
return await workflow('child', { n: 1 });`,
    },
    replies: [
      use(['Workflow', { name: 'parent' }]),
      say('launched-parent'),
      say('nesting-done'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-slash-command',
    unordered: true,
    args: ['-p', '/greet world', '--yolo'],
    files: {
      '.qoder/workflows/greet.js': `export const meta = {
  name: 'greet',
  description: 'Greet someone',
  whenToUse: 'When asked to greet',
  phases: [{ title: 'Say', detail: 'Return greeting' }],
};
return 'hello ' + String(args);`,
    },
    replies: [
      use(['Workflow', { name: 'greet', args: 'world' }]),
      say('launched-greet'),
      say('greeted'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-slash-workflows-unavailable',
    args: ['-p', '/workflows'],
    differs: ['exit', 'opening', 'stdout', 'stderr', 'request'],
    zigExit: 1,
    zigCheck: (zig) => {
      const errs: string[] = [];
      const text = JSON.stringify(zig.stdout);
      if (!text.includes('/workflows is not supported by <cli>')) {
        errs.push(`Expected /workflows refusal in stdout, got: ${text}`);
      }
      if (zig.requests.length !== 0) {
        errs.push(`Expected 0 model requests, got ${zig.requests.length}`);
      }
      return errs;
    },
    replies: [hello],
    exit: 0,
  },
  {
    name: 'workflow-skill-and-authoring',
    compareTools: ['Workflow'],
    args: ['-p', 'load workflow skills', '--yolo'],
    files: {
      '.qoder/workflows/greet.js': `export const meta = {
  name: 'greet',
  description: 'Greet someone',
  inputSchema: { type: 'object', properties: { who: { type: 'string' } } },
};
return args;`,
    },
    replies: [
      use(['Skill', { skill: 'greet', args: '{"who":"ada"}' }]),
      use(['Skill', { skill: 'workflow-authoring' }]),
      say('skills-loaded'),
    ],
    exit: 0,
  },
  {
    name: 'workflow-desc-full-without-skill',
    compareTools: ['Workflow'],
    args: ['-p', 'hi', '--tools', 'Workflow'],
    omitted: [' - Prefer dedicated tools over Bash'],
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  {
    name: 'workflow-ultracode-on-flag',
    provider: gpt,
    args: ['-p', 'inspect repo', '--reasoning-effort', 'ultracode'],
    replies: [helloResponses],
    exit: 0,
    requests: 1,
  },
  {
    name: 'workflow-ultracode-on-settings',
    provider: gpt,
    settings: { ultracode: true },
    args: ['-p', 'inspect repo'],
    replies: [helloResponses],
    exit: 0,
    requests: 1,
  },
  {
    name: 'workflow-ultracode-off-overrides',
    provider: gpt,
    settings: { ultracode: true },
    args: ['-p', 'inspect repo', '--reasoning-effort', 'high'],
    replies: [helloResponses],
    exit: 0,
    requests: 1,
  },
  {
    name: 'workflow-ultracode-off-resume',
    provider: gpt,
    args: ['-p', 'turn one', '--reasoning-effort', 'ultracode', '--session-id', sessionId],
    then: [['-p', 'turn two', '--resume', sessionId]],
    replies: [helloResponses, helloResponses],
    exit: 0,
  },
  {
    name: 'workflow-ultracode-keyword-headless',
    args: ['-p', 'ultracode audit this repo'],
    replies: [hello],
    exit: 0,
    requests: 1,
  },
  // ---- subagent JIT AGENTS.md and rules
  {
    name: 'subagent-agents-md-subdir',
    args: ['-p', 'hi', '--yolo'],
    setup: 'mkdir -p .git',
    files: {
      'AGENTS.md': 'root agents\n',
      'other/a.txt': 'other\n',
      'sub/AGENTS.md': 'when asked for the sub code, say SUB-99\n',
      'sub/file.txt': 'hello\n',
      'sub/other.txt': 'world\n',
    },
    replies: [use(agent('look')), hello],
    agents: {
      look: [
        use(['Read', { file_path: '<ws>/other/a.txt' }]),
        use(['Read', { file_path: '<ws>/sub/file.txt' }]),
        use(['Read', { file_path: '<ws>/sub/other.txt' }]),
        say('done'),
      ],
    },
    exit: 0,
    requests: 6,
  },
  {
    name: 'subagent-agents-md-levels-rules',
    differs: ['request[3].body.messages[3].content'],
    args: ['-p', 'hi', '--yolo'],
    setup: 'mkdir -p .git',
    files: {
      '.qoder/rules/r.md': md('paths: ["a/**"]', 'RULE-A'),
      'a/AGENTS.md': 'LEVEL-A\n@./extra.md\n',
      'a/extra.md': 'EXTRA-A\n',
      'a/AGENTS.local.md': 'LOCAL-A\n',
      'a/b/AGENTS.md': 'LEVEL-B\n',
      'a/b/AGENTS.local.md': 'LOCAL-B\n',
      'a/b/file.txt': 'deep\n',
    },
    replies: [use(agent('deep')), hello],
    agents: {
      deep: [use(['Read', { file_path: '<ws>/a/b/file.txt' }]), say('done')],
    },
    zigCheck: (zig) => {
      const subReq = JSON.stringify(zig.requests[3]?.body ?? {});
      return subReq.includes('EXTRA-A') ? [] : ['expected @./extra.md import to be delivered to subagent'];
    },
    exit: 0,
    requests: 4,
  },
  {
    name: 'subagent-agents-md-deny',
    args: ['-p', 'hi', '--yolo'],
    setup: 'mkdir -p .git',
    files: {
      '.qoder/settings.json': JSON.stringify({ permissions: { deny: ['Read(/sub/AGENTS.md)'] } }),
      'sub/AGENTS.md': 'DENIED-SUB-99\n',
      'sub/file.txt': 'hello\n',
      'ok/AGENTS.md': 'ALLOWED-OK-99\n',
      'ok/file.txt': 'world\n',
    },
    replies: [use(agent('check')), hello],
    agents: {
      check: [
        use(['Read', { file_path: '<ws>/sub/file.txt' }], ['Read', { file_path: '<ws>/ok/file.txt' }]),
        say('done'),
      ],
    },
    zigCheck: (zig) => {
      const raw = JSON.stringify(zig.requests);
      const out: string[] = [];
      if (raw.includes('DENIED-SUB-99')) out.push('Read-denied sub/AGENTS.md leaked');
      if (!raw.includes('ALLOWED-OK-99')) out.push('allowed ok/AGENTS.md was not injected');
      return out;
    },
    exit: 0,
    requests: 4,
  },
  {
    name: 'subagent-agents-md-bare',
    args: ['-p', 'hi'],
    setup: 'mkdir -p .git',
    files: {
      'AGENTS.md': 'ROOT-AGENTS\n',
      'sub/AGENTS.md': 'SUB-BARE-99\n',
      'sub/file.txt': 'hello\n',
    },
    replies: [use(agent('explore-sub', { subagent_type: 'Explore' })), hello],
    agents: {
      'explore-sub': [use(['Read', { file_path: '<ws>/sub/file.txt' }]), say('done')],
    },
    exit: 0,
    requests: 4,
  },
  {
    name: 'subagent-agents-md-resume',
    unordered: true,
    args: ['-p', 'hi', '--yolo'],
    env: teams,
    setup: 'mkdir -p .git',
    files: {
      'sub/AGENTS.md': 'SUB-RESUME-99\n',
      'sub/file.txt': 'one\n',
      'sub/other.txt': 'two\n',
    },
    replies: [use(later('bg-sub')), hello, use(send('general-purpose', 'go on')), say('sent'), say('seen')],
    agents: {
      'bg-sub': [
        { ...use(['Read', { file_path: '<ws>/sub/file.txt' }]), delay: 500 },
        say('first'),
        { ...use(['Read', { file_path: '<ws>/sub/other.txt' }]), delay: 700 },
        say('second'),
      ],
    },
    exit: 0,
    requests: 9,
  },
  {
    name: 'subagent-agents-md-symlink-escape',
    differs: ['request'],
    args: ['-p', 'hi', '--yolo'],
    setup:
      'mkdir -p .git ../outside sub imp && ' +
      'printf "OUTSIDE_SECRET\\n" > ../outside/secret.md && ' +
      'ln -s ../../outside/secret.md sub/AGENTS.md && ' +
      'printf "hi\\n" > sub/file.txt && ' +
      'printf "IMP_OK\\n@./link.md\\n" > imp/AGENTS.md && ' +
      'ln -s ../../outside/secret.md imp/link.md && ' +
      'printf "hi\\n" > imp/file.txt',
    replies: [use(agent('esc')), hello],
    agents: {
      esc: [
        use(['Read', { file_path: '<ws>/sub/file.txt' }], ['Read', { file_path: '<ws>/imp/file.txt' }]),
        say('done'),
      ],
    },
    zigCheck: (zig) => {
      const raw = JSON.stringify(zig.requests);
      const out: string[] = [];
      if (raw.includes('OUTSIDE_SECRET')) out.push('symlinked AGENTS.md or @import leaked OUTSIDE_SECRET');
      if (!raw.includes('IMP_OK')) out.push('in-workspace parent imp/AGENTS.md was not injected');
      return out;
    },
    exit: 0,
    requests: 4,
  },
  {
    name: 'subagent-agents-md-compact',
    unordered: true,
    differs: ['stdout', 'request'],
    args: ['-p', 'hi', '--yolo'],
    provider: small,
    setup: 'mkdir -p .git',
    files: {
      'AGENTS.md': 'ROOT-1\n',
      'sub/AGENTS.md': 'SUB-COMPACT-99\n',
      'sub/file.txt': 'one\n',
      b2: 'two\n',
      b3: 'three\n',
    },
    replies: [use(agent('long-jit')), hello],
    agents: {
      'long-jit': [
        use(['Read', { file_path: '<ws>/sub/file.txt' }]),
        sized(use(['Read', { file_path: '<ws>/b2' }]), 45_000),
        say('<summary>agent:long-jit</summary>'),
        use(['Read', { file_path: '<ws>/b3' }]),
        say('fin'),
      ],
    },
    zigCheck: (zig) => {
      const raw = JSON.stringify(zig.requests);
      const count = raw.split('SUB-COMPACT-99').length - 1;
      return count < 2 ? [`expected SUB-COMPACT-99 to be re-injected after subagent compaction (saw ${count})`] : [];
    },
    exit: 0,
    requests: 7,
  },
];

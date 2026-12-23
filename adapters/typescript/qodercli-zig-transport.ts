/**
 * Runs qodercli-zig from the Qoder Agent SDK for TypeScript.
 *
 * The SDK sends its sessions to a shared daemon, which qodercli-zig does not
 * have. Only a custom transport starts one process per session:
 *
 *   import { query, qodercliAuth } from '@qoder-ai/qoder-agent-sdk';
 *   import { qodercliZig } from './qodercli-zig-transport.ts';
 *
 *   query({ prompt, options: { auth: qodercliAuth(), transport: qodercliZig('/path/to/qodercli-zig') } });
 *
 * Models come from `settings.providers` in the Qoder settings. Options that
 * qodercli-zig does not support throw instead of being ignored. Tested with
 * SDK commit 5daa410e (v1.1.114).
 */
import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import type { ProcessTransportOptions, QueryTransportProvider, Transport } from '@qoder-ai/qoder-agent-sdk';

const GRACE_MS = 5000;
const STDERR_TAIL = 8 * 1024;
const MAX_LINE = 32 * 1024 * 1024;

type Message = Awaited<ReturnType<ReturnType<Transport['readMessages']>['next']>>['value'] & object;
type Options = ProcessTransportOptions & Record<string, any>;

/** Creates a transport for every session. */
export function qodercliZig(cliPath: string): QueryTransportProvider<ProcessTransportOptions> {
  return { create: (options) => new ZigTransport(cliPath, options) };
}

/** The SDK reads `exitCode` to tell a failed turn from a crash. */
class ExitError extends Error {
  exitCode: number | null;
  signal: string | null;
  constructor(exitCode: number | null, signal: string | null, stderr: string) {
    const how = signal ? `was killed by ${signal}` : `exited with code ${exitCode}`;
    super(`qodercli-zig ${how}${stderr ? `\n${stderr}` : ''}`);
    this.name = 'QoderCliProcessError';
    this.exitCode = exitCode;
    this.signal = signal;
  }
}

class ZigTransport implements Transport {
  readonly #cliPath: string;
  readonly #options: Options;
  #child: ChildProcessWithoutNullStreams | null = null;
  #started: Promise<void> | null = null;
  #exited: Promise<{ code: number | null; signal: string | null }> | null = null;
  #closed: Promise<void> | null = null;
  #ended = false;
  #stderr = '';

  constructor(cliPath: string, options: ProcessTransportOptions) {
    this.#cliPath = cliPath;
    this.#options = options as Options;
  }

  /** The SDK calls this more than once and expects the same promise. */
  initialize(): Promise<void> {
    this.#started ??= this.#start();
    return this.#started;
  }

  async #start(): Promise<void> {
    if (this.#closed) throw new Error('The transport is closed');
    const o = this.#options;
    const child = spawn(this.#cliPath, buildArgs(o), { cwd: o.cwd, env: buildEnv(o), stdio: ['pipe', 'pipe', 'pipe'] });
    this.#exited = new Promise((resolve) => child.once('close', (code, signal) => resolve({ code, signal })));
    child.stdin.on('error', () => {}); // the exit code tells more than EPIPE
    child.stderr.setEncoding('utf8').on('data', (text: string) => {
      this.#stderr = (this.#stderr + text).slice(-STDERR_TAIL);
      o.stderrHandler?.(text);
    });
    o.abortController?.signal.addEventListener('abort', () => void this.close(), { once: true });
    await once(child, 'spawn'); // rejects when the program cannot be started
    this.#child = child;
  }

  async write(data: string): Promise<void> {
    if (!this.isReady() || this.#ended) throw new Error('The transport is not open for writing');
    const { stdin } = this.#child!;
    if (!stdin.write(`${data}\n`)) await Promise.race([once(stdin, 'drain'), this.#exited]);
  }

  async *readMessages(): AsyncGenerator<Message, void, unknown> {
    await this.initialize();
    const decoder = new TextDecoder();
    let rest = '';
    for await (const chunk of this.#child!.stdout) {
      const lines = (rest + decoder.decode(chunk, { stream: true })).split('\n');
      rest = lines.pop()!;
      if (rest.length > MAX_LINE) throw new Error('qodercli-zig sent a line that is too long');
      for (const line of lines) if (line.trim()) yield parse(line);
    }
    if (rest.trim()) yield parse(rest);
    const { code, signal } = await this.#exited!;
    if (code !== 0 && !this.#closed) throw new ExitError(code, signal, this.#stderr.trim());
  }

  endInput(): void {
    this.#ended = true;
    this.#child?.stdin.end();
  }

  close(): Promise<void> {
    this.#closed ??= this.#stop();
    return this.#closed;
  }

  async #stop(): Promise<void> {
    await this.#started?.catch(() => {});
    const child = this.#child;
    if (!child) return;
    this.endInput();
    child.stdout.resume(); // a full pipe would keep the process from ending
    for (const signal of ['SIGTERM', 'SIGKILL'] as const) {
      if (await this.#exitsWithin(this.#options.closeGraceMs ?? GRACE_MS)) return;
      child.kill(signal);
    }
    await this.#exited;
  }

  async #exitsWithin(ms: number): Promise<boolean> {
    let timer: NodeJS.Timeout | undefined;
    const late = new Promise<false>((resolve) => {
      timer = setTimeout(resolve, ms, false);
    });
    try {
      return await Promise.race([this.#exited!.then(() => true), late]);
    } finally {
      clearTimeout(timer);
    }
  }

  isReady(): boolean {
    const child = this.#child;
    return child !== null && !this.#closed && child.exitCode === null && child.signalCode === null;
  }
}

function parse(line: string): Message {
  try {
    return JSON.parse(line);
  } catch {
    throw new Error(`qodercli-zig sent a line that is not JSON (${line.length} characters)`);
  }
}

// ---- arguments ---------------------------------------------------------------

/** Set, and more than an empty list or `false`. */
function given(value: unknown): boolean {
  return value !== undefined && value !== null && value !== false && !(Array.isArray(value) && value.length === 0);
}

const UNSUPPORTED = [
  'agent', 'asyncUserInteraction', 'business', 'enableFileCheckpointing', 'extensions', 'mcpClientCapabilities', 'modelScene',
  'plugins', 'resumeDropsTurn', 'resumeSessionAt', 'securityScan', 'sessionMirror', 'vpcEndpoint',
];

/** Follows `RuntimeLaunchOptionsBuilder.buildArgs` of the SDK, which is not exported. */
export function buildArgs(o: Options): string[] {
  for (const name of UNSUPPORTED) if (given(o[name])) throw new Error(`The option "${name}" is not supported by qodercli-zig`);
  if (o.canUseTool && o.permissionPromptToolName) throw new Error('canUseTool cannot be used with permissionPromptToolName');

  const args = ['--print', '--output-format', 'stream-json', '--input-format', 'stream-json'];
  const value = (flag: string, x: unknown) => {
    if (x !== undefined && x !== null && x !== '') args.push(flag, String(x));
  };
  const flag = (name: string, on: unknown) => {
    if (on) args.push(name);
  };
  const each = (name: string, list: readonly string[] | undefined) => {
    for (const x of list ?? []) args.push(name, x);
  };

  flag('--no-session-persistence', o.persistSession === false);
  value('--model', o.model);
  value('--proxy', o.proxy);
  flag('--debug', o.debug);
  if (o.resume) args.push('--resume', o.resume);
  else flag('--continue', o.continue);
  value('--session-id', o.sessionId);
  flag('--fork-session', o.forkSession);
  if (o.permissionMode === 'yolo') args.push('--yolo');
  else value('--permission-mode', o.permissionMode);
  flag('--dangerously-skip-permissions', o.allowDangerouslySkipPermissions && o.permissionMode !== 'yolo');
  flag('--include-partial-messages', o.includePartialMessages);
  flag('--include-hook-events', o.includeHookEvents);
  each('--allowed-tools', o.allowedTools);
  each('--disallowed-tools', o.disallowedTools);
  args.push('--tools', Array.isArray(o.tools) ? o.tools.join(',') : 'default');
  value('--permission-prompt-tool', o.canUseTool ? 'stdio' : o.permissionPromptToolName);
  if (o.mcpServers && Object.keys(o.mcpServers).length > 0) args.push('--mcp-config', JSON.stringify({ mcpServers: plainServers(o.mcpServers) }));
  each('--allowed-mcp-server-names', o.allowedMcpServerNames);
  flag('--strict-mcp-config', o.strictMcpConfig);
  value('--settings', settings(o));
  if (o.settingSources !== undefined) args.push('--setting-sources', o.settingSources.join(','));
  args.push('--disable-builtin-skills');
  each('--add-dir', o.additionalDirectories);
  value('--max-turns', o.maxTurns);
  for (const [name, x] of Object.entries(o.extraArgs ?? {})) args.push(`--${name}`, ...(x === null ? [] : [x as string]));
  return args;
}

/** Servers in this process keep their implementation here. */
function plainServers(servers: Record<string, any>): Record<string, unknown> {
  return Object.fromEntries(
    Object.entries(servers).map(([name, config]) => {
      if (config.type === 'sdk') return [name, { type: 'sdk', name }];
      const { tools: _policies, instance: _instance, ...rest } = config;
      return [name, rest];
    }),
  );
}

const POLICIES: Record<string, 'allow' | 'ask' | 'deny'> = { always_allow: 'allow', always_ask: 'ask', always_deny: 'deny' };

/** Tool policies of MCP servers become permission rules. */
function settings(o: Options): string | undefined {
  const rules: Record<'allow' | 'ask' | 'deny', string[]> = { allow: [], ask: [], deny: [] };
  const add = (server: string, policies: any[] | undefined) => {
    for (const p of policies ?? []) if (POLICIES[p.permission_policy]) rules[POLICIES[p.permission_policy]].push(ruleName(server, p.name));
  };
  for (const [server, policies] of Object.entries(o.mcpToolPolicies ?? {})) add(server, policies as any[]);
  for (const [server, config] of Object.entries(o.mcpServers ?? {})) if (Array.isArray((config as any).tools)) add(server, (config as any).tools);
  const any = Object.values(rules).some((list) => list.length > 0);
  if (typeof o.settings === 'string') {
    if (any) throw new Error('MCP tool policies need `settings` to be an object with qodercli-zig, not a file');
    return o.settings || undefined;
  }
  const merged: Record<string, any> = { ...o.settings };
  const mode = merged.permissions?.defaultMode;
  if (mode !== undefined) {
    const names: Record<string, string> = { acceptEdits: 'accept_edits', bypassPermissions: 'bypass_permissions', yolo: 'bypass_permissions', dontAsk: 'dont_ask' };
    merged.general = { defaultPermissionMode: names[mode] ?? mode, ...merged.general };
  }
  if (any) {
    merged.permissions = { ...merged.permissions };
    for (const kind of ['allow', 'ask', 'deny'] as const) merged.permissions[kind] = [...new Set([...(merged.permissions[kind] ?? []), ...rules[kind]])];
  }
  return Object.keys(merged).length > 0 ? JSON.stringify(merged) : undefined;
}

function ruleName(server: string, tool: string): string {
  if (tool.startsWith('mcp__')) return tool;
  const names = [segment(server), tool === '*' ? '*' : segment(tool)];
  if (names.includes('')) throw new Error(`Invalid MCP tool policy name for server "${server}" and tool "${tool}"`);
  return `mcp__${names.join('__')}`;
}

/** Must agree with `segment` in src/mcp/names.zig, or a policy would match no tool. */
function segment(name: string): string {
  const slug = name.replace(/[^a-zA-Z0-9_-]/g, '_').replace(/_+/g, '_').replace(/^_|_$/g, '');
  if (!/[^\x00-\x7f]/.test(name)) return slug;
  return `${slug || 'u'}_${createHash('sha256').update(name).digest('hex').slice(0, 12)}`;
}

/** No credentials of a Qoder account: qodercli-zig has no use for them. */
function buildEnv(o: Options): NodeJS.ProcessEnv {
  const env = { ...(o.env ?? process.env), QODER_AGENT_SDK_ENTRYPOINT: 'sdk-ts-zig' } as NodeJS.ProcessEnv;
  for (const name of ['QODER_SDK_AUTH_PAYLOAD_FILE', 'QODER_PERSONAL_ACCESS_TOKEN', 'QODER_SERVICE_ACCOUNT_KEY', 'NODE_OPTIONS']) delete env[name];
  return env;
}

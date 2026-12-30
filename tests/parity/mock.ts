// A local provider: replies are chosen by the first path segment, by the
// conversation, and by the number of requests that conversation already made.
import { createConnection, createServer, type Socket } from 'node:net';
import type { Reply } from './sse.ts';

export interface Recorded {
  method: string;
  path: string;
  headers: Record<string, string>;
  body: any;
  /** The prompt of the agent that asks; '' for the main conversation. */
  route: string;
}

/**
 * The key of `routes` that a text of the first user message is equal to.
 * Agents run at the same time, so the order of their requests says nothing.
 * After a compaction the prompt is gone; the summary can say `agent:<key>`.
 */
function routeOf(body: any, routes: Record<string, Reply[]>): string {
  const list = body?.messages ?? body?.contents ?? (Array.isArray(body?.input) ? body.input : []);
  const first = list.find((m: any) => m.role === 'user');
  const parts = first?.content ?? first?.parts ?? [];
  const texts: string[] = typeof parts === 'string' ? [parts] : parts.map((b: any) => b.text ?? '');
  return Object.keys(routes).find((k) => k && texts.some((t) => t.trim() === k || t.includes(`agent:${k}`))) ?? '';
}

function lastMatch(text: string, re: RegExp): string | undefined {
  let out: string | undefined;
  for (const m of text.matchAll(re)) out = m[1];
  return out;
}

function expandReply(body: string, reqText: string): string {
  let out = body;
  if (out.includes('<last_task_id>')) {
    const id = lastMatch(reqText, /(?:<task-id>|ID: )(b[0-9a-z]{8})\b/g);
    if (id) out = out.replaceAll('<last_task_id>', () => id);
  }
  if (out.includes('<last_output_file>')) {
    const file = lastMatch(reqText, /(?:<output-file>|Output is being written to: )([^<"\\\n]+?\.output)/g);
    if (file) out = out.replaceAll('<last_output_file>', () => file);
  }
  if (out.includes('<last_wf_task_id>')) {
    const id = lastMatch(reqText, /(?:<task-id>|Task ID: )(wf-[0-9a-f-]{12})\b/g);
    if (id) out = out.replaceAll('<last_wf_task_id>', () => id);
  }
  if (out.includes('<last_wf_run_id>')) {
    const id = lastMatch(reqText, /Run ID: (wf_[0-9a-f-]{12})\b/g);
    if (id) out = out.replaceAll('<last_wf_run_id>', () => id);
  }
  if (out.includes('<last_wf_script_path>')) {
    const file = lastMatch(reqText, /Script file: ([^\n"\\]+?\.js)/g);
    if (file) out = out.replaceAll('<last_wf_script_path>', () => file);
  }
  return out;
}

export function startMock() {
  const scripts = new Map<string, Record<string, Reply[]>>();
  const requests = new Map<string, Recorded[]>();
  const server = Bun.serve({
    port: 0,
    hostname: '127.0.0.1',
    idleTimeout: 120,
    async fetch(req) {
      const url = new URL(req.url);
      if (url.pathname === '/_hook/deny') {
        await req.text();
        return new Response(
          JSON.stringify({
            hookSpecificOutput: {
              hookEventName: 'PreToolUse',
              permissionDecision: 'deny',
              permissionDecisionReason: 'blocked by http hook',
            },
          }),
          { status: 200, headers: { 'content-type': 'application/json' } },
        );
      }
      const key = url.pathname.split('/')[1] ?? '';
      const seen = requests.get(key);
      const routes = scripts.get(key);
      if (!seen || !routes) return new Response('unknown scenario', { status: 404 });
      const text = await req.text();
      let body: any = text;
      try {
        body = JSON.parse(text);
      } catch {}
      const route = routeOf(body, routes);
      seen.push({
        method: req.method,
        path: url.pathname.slice(key.length + 1) + url.search,
        headers: Object.fromEntries(req.headers),
        body,
        route,
      });
      const n = seen.filter((r) => r.route === route).length;
      const script = routes[route];
      const reply = script[Math.min(n, script.length) - 1];
      if (reply.delay) await Bun.sleep(reply.delay);
      const stream = new ReadableStream({
        start(controller) {
          // Every response has an id of its own; QC joins answers with the same one.
          const id = route ? `${Object.keys(routes).indexOf(route)}-${n}` : `${n}`;
          const body = expandReply(reply.body, text).replaceAll(/"(chatcmpl|msg|resp)[-_]1"/g, `"$1-${id}"`);
          controller.enqueue(new TextEncoder().encode(body));
          if (!reply.hang) controller.close();
        },
      });
      return new Response(stream, {
        status: reply.status ?? 200,
        headers: { 'content-type': (reply.status ?? 200) < 300 ? 'text/event-stream' : 'application/json', ...reply.headers },
      });
    },
  });
  return {
    port: server.port,
    /** `agents`: what agents get, by their prompt. */
    register(key: string, script: Reply[], agents: Record<string, Reply[]> = {}) {
      scripts.set(key, { '': script, ...agents });
      requests.set(key, []);
    },
    /** Those of the main conversation, then those of each agent. */
    requests: (key: string) => {
      const order = Object.keys(scripts.get(key) ?? {});
      return [...(requests.get(key) ?? [])].sort((a, b) => order.indexOf(a.route) - order.indexOf(b.route));
    },
    stop: () => server.stop(true),
  };
}

/**
 * Minimal RFC 1928 / RFC 1929 SOCKS5 proxy for parity tests. Resolves
 * `mock.invalid` to `127.0.0.1` so `socks5h://` remote DNS is exercised
 * without touching external DNS.
 */
export async function startSocksProxy(auth?: { user: string; pass: string }) {
  const sockets = new Set<Socket>();
  const server = createServer((client) => {
    sockets.add(client);
    client.on('close', () => sockets.delete(client));
    let buf = Buffer.alloc(0);
    let stage: 'greet' | 'auth' | 'connect' | 'relay' = 'greet';
    let upstream: Socket | null = null;

    const fail = () => {
      client.destroy();
      upstream?.destroy();
    };

    const advance = () => {
      while (stage !== 'relay') {
        if (stage === 'greet') {
          if (buf.length < 2) return;
          const ver = buf[0];
          const nmethods = buf[1];
          if (ver !== 5) return fail();
          if (buf.length < 2 + nmethods) return;
          const methods = buf.subarray(2, 2 + nmethods);
          buf = buf.subarray(2 + nmethods);
          const wanted = auth ? 2 : 0;
          if (!methods.includes(wanted)) {
            client.end(Buffer.from([5, 0xff]));
            return;
          }
          client.write(Buffer.from([5, wanted]));
          stage = auth ? 'auth' : 'connect';
        } else if (stage === 'auth') {
          if (buf.length < 2) return;
          const ver = buf[0];
          const ulen = buf[1];
          if (ver !== 1) return fail();
          if (buf.length < 2 + ulen + 1) return;
          const plen = buf[2 + ulen];
          if (buf.length < 3 + ulen + plen) return;
          const user = buf.subarray(2, 2 + ulen).toString('utf8');
          const pass = buf.subarray(3 + ulen, 3 + ulen + plen).toString('utf8');
          buf = buf.subarray(3 + ulen + plen);
          if (user !== auth!.user || pass !== auth!.pass) {
            client.end(Buffer.from([1, 1]));
            return;
          }
          client.write(Buffer.from([1, 0]));
          stage = 'connect';
        } else if (stage === 'connect') {
          if (buf.length < 4) return;
          const ver = buf[0];
          const cmd = buf[1];
          const atyp = buf[3];
          if (ver !== 5 || cmd !== 1) {
            client.end(Buffer.from([5, 7, 0, 1, 0, 0, 0, 0, 0, 0]));
            return;
          }
          let host = '';
          let offset = 4;
          if (atyp === 1) {
            if (buf.length < 10) return;
            host = `${buf[4]}.${buf[5]}.${buf[6]}.${buf[7]}`;
            offset = 8;
          } else if (atyp === 3) {
            if (buf.length < 5) return;
            const dlen = buf[4];
            if (buf.length < 5 + dlen + 2) return;
            host = buf.subarray(5, 5 + dlen).toString('utf8');
            offset = 5 + dlen;
          } else if (atyp === 4) {
            if (buf.length < 22) return;
            const parts: string[] = [];
            for (let i = 0; i < 16; i += 2) parts.push(buf.readUInt16BE(4 + i).toString(16));
            host = parts.join(':');
            offset = 20;
          } else {
            client.end(Buffer.from([5, 8, 0, 1, 0, 0, 0, 0, 0, 0]));
            return;
          }
          const port = buf.readUInt16BE(offset);
          const rest = buf.subarray(offset + 2);
          buf = Buffer.alloc(0);
          stage = 'relay';

          const targetHost = host.toLowerCase() === 'mock.invalid' ? '127.0.0.1' : host;
          client.pause();
          upstream = createConnection({ host: targetHost, port }, () => {
            client.write(Buffer.from([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]));
            if (rest.length > 0) upstream!.write(rest);
            client.pipe(upstream!);
            upstream!.pipe(client);
            client.resume();
          });
          sockets.add(upstream);
          upstream.on('close', () => sockets.delete(upstream!));
          upstream.on('error', () => {
            if (!client.destroyed) client.end(Buffer.from([5, 5, 0, 1, 0, 0, 0, 0, 0, 0]));
          });
          client.on('error', () => upstream?.destroy());
          return;
        }
      }
    };

    client.on('data', (chunk: Buffer) => {
      if (stage === 'relay') return;
      buf = Buffer.concat([buf, chunk]);
      advance();
    });
  });

  await new Promise<void>((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => {
      server.off('error', reject);
      resolve();
    });
  });
  const addr = server.address();
  const port = typeof addr === 'object' && addr ? addr.port : 0;
  return {
    port,
    stop() {
      for (const s of sockets) s.destroy();
      server.close();
    },
  };
}

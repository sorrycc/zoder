// A local provider: replies are chosen by the first path segment and the
// number of requests that segment has already seen.
import type { Reply } from './sse.ts';

export interface Recorded {
  method: string;
  path: string;
  headers: Record<string, string>;
  body: any;
}

export function startMock() {
  const replies = new Map<string, Reply[]>();
  const requests = new Map<string, Recorded[]>();
  const server = Bun.serve({
    port: 0,
    hostname: '127.0.0.1',
    idleTimeout: 120,
    async fetch(req) {
      const url = new URL(req.url);
      const key = url.pathname.split('/')[1] ?? '';
      const seen = requests.get(key);
      const script = replies.get(key);
      if (!seen || !script) return new Response('unknown scenario', { status: 404 });
      const text = await req.text();
      let body: any = text;
      try {
        body = JSON.parse(text);
      } catch {}
      seen.push({
        method: req.method,
        path: url.pathname.slice(key.length + 1) + url.search,
        headers: Object.fromEntries(req.headers),
        body,
      });
      const reply = script[Math.min(seen.length, script.length) - 1];
      if (reply.delay) await Bun.sleep(reply.delay);
      const stream = new ReadableStream({
        start(controller) {
          // Every response has an id of its own; QC joins answers with the same one.
          const body = reply.body.replaceAll(/"(chatcmpl|msg|resp)[-_]1"/g, `"$1-${seen.length}"`);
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
    register(key: string, script: Reply[]) {
      replies.set(key, script);
      requests.set(key, []);
    },
    requests: (key: string) => requests.get(key) ?? [],
    stop: () => server.stop(true),
  };
}

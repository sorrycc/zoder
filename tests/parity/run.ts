// Runs every scenario against QC (from source) and zoder with the same
// mock provider, and reports differences. See ALLOWED_DIFFS.md.
//
//   bun tests/parity/run.ts <zoder binary> [name-filter...]
//
// QC is the commit in QC_COMMIT, see qc.ts. Its results are kept in
// ~/.cache/zoder/parity and reused as long as QC, the scenario and this
// harness are the same; a difference is only reported after QC ran again.
// PARITY_CACHE=off runs QC every time, PARITY_CACHE=<dir> keeps them there.
// PARITY_JOBS=<n> sets how many scenarios run at a time. PARITY_DUMP=<dir>
// writes both normalized sides. Only one full run goes on at a time on a
// computer; others wait. Runs with a filter do not.
import { Database } from 'bun:sqlite';
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync, existsSync } from 'node:fs';
import { availableParallelism, tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { startMock, startSocksProxy } from './mock.ts';
import { frames, opening, plain, request, type Paths } from './normalize.ts';
import { cacheRoot, qcCheckout } from './qc.ts';
import { scenarios, type Scenario } from './scenarios.ts';
import type { Reply } from './sse.ts';

const CONCURRENCY = Number(process.env.PARITY_JOBS || Math.min(8, Math.max(4, availableParallelism() >> 1)));
if (!Number.isInteger(CONCURRENCY) || CONCURRENCY < 1) throw new Error('PARITY_JOBS must be a positive number');
const TIMEOUT_MS = 60_000;
const [binaryArg, ...filters] = process.argv.slice(2);
if (!binaryArg) throw new Error('usage: run.ts <binary> [filter...]');
/** "-" runs QC only, to record its results. */
const binary = binaryArg === '-' ? '-' : resolve(binaryArg);
const qcSource = qcCheckout();
const qcDir = qcSource.dir;
const mock = startMock();
const socks = await startSocksProxy();
const socksAuth = await startSocksProxy({ user: 'alice', pass: 'secret' });
const root = realpathSync(mkdtempSync(join(tmpdir(), 'qz-parity-')));
/**
 * Bun's cache of QC's transpiled source, for all scenarios: in each one's own
 * HOME it is about 1000 files and 18 MB, written again at every start.
 */
const bunCache = join(root, 'bun-cache');

interface Outcome {
  exit: number | null;
  stdout: any;
  stderr: string;
  requests: ReturnType<typeof request>[];
  opening: string[];
}

async function runSide(s: Scenario, side: 'qc' | 'zig'): Promise<Outcome> {
  const key = `${s.name}-${side}`;
  const base = join(root, key);
  const paths: Paths = { cwd: join(base, 'ws'), home: join(base, 'home'), port: mock.port!, socksPort: socks.port, socksAuthPort: socksAuth.port };
  mkdirSync(paths.cwd, { recursive: true });
  mkdirSync(join(paths.home, '.qoder'), { recursive: true });
  const here = (list: Reply[]) => list.map((r) => ({ ...r, body: r.body.replaceAll('<ws>', paths.cwd) }));
  mock.register(key, here(s.replies), Object.fromEntries(Object.entries(s.agents ?? {}).map(([prompt, list]) => [prompt.replaceAll('<ws>', paths.cwd), here(list)])));

  const provider = { baseUrl: `http://127.0.0.1:${mock.port}/${key}`, apiKey: 'testkey', models: [{ model: 'm1' }], ...s.provider };
  const settings = { ...(s.noProvider ? {} : { providers: { [s.name]: provider, ...(s.other && { [`${s.name}-other`]: { ...provider, ...s.other } }) } }), ...s.settings };
  const fill = (s: string) =>
    s
      .replaceAll('<fixtures>', join(import.meta.dir, '../fixtures'))
      .replaceAll('<mock>', `127.0.0.1:${mock.port}`)
      .replaceAll('<mock-port>', String(mock.port))
      .replaceAll('<socks>', `127.0.0.1:${socks.port}`)
      .replaceAll('<socks-auth>', `127.0.0.1:${socksAuth.port}`)
      .replaceAll('<key>', key);
  writeFileSync(join(paths.home, '.qoder/settings.json'), fill(JSON.stringify(settings)));
  for (const [name, body] of Object.entries(s.files ?? {})) {
    const file = name.startsWith('~/') ? join(paths.home, name.slice(2)) : join(paths.cwd, name);
    mkdirSync(dirname(file), { recursive: true });
    writeFileSync(file, fill(body));
  }
  const baseEnv: Record<string, string> = {
    PATH: `${join(base, 'bin')}:${process.env.PATH}`,
    HOME: paths.home,
    TERM: 'dumb',
    NO_COLOR: '1',
    GIT_CONFIG_NOSYSTEM: '1',
  };
  const env: Record<string, string> = { ...baseEnv };
  for (const [k, v] of Object.entries(s.env ?? {})) {
    if (v === undefined) delete env[k];
    else env[k] = fill(v.replaceAll('<ws>', paths.cwd));
  }
  if (s.setup) {
    const date = '2026-01-02T03:04:05Z';
    const r = Bun.spawnSync(['sh', '-c', s.setup], { cwd: paths.cwd, env: { ...env, PATH: env.PATH ? `${env.PATH}:${baseEnv.PATH}` : baseEnv.PATH, GIT_AUTHOR_DATE: date, GIT_COMMITTER_DATE: date } });
    if (r.exitCode !== 0) throw new Error(`${s.name}: setup failed: ${r.stderr}`);
  }
  if (side === 'qc') {
    Object.assign(env, {
      BRAND_NAME: 'Qoder',
      BRAND_USER_CONFIG_DIR_NAME: '.qoder',
      BRAND_PROJECT_CONFIG_DIR_NAME: '.qoder',
      BRAND_ENV_PREFIX: 'QODER_',
      BRAND_FIXED_ENV_PREFIX: 'QODER_',
      BUN_RUNTIME_TRANSPILER_CACHE_PATH: bunCache,
    });
  }
  // The runs of one scenario share their directories and the reply script.
  const outcomes: { exit: number | null; stdout: string; stderr: string }[] = [];
  const runs = [s.args, ...(s.then ?? [])];
  for (let i = 0; i < runs.length; i++) {
    if (i > 0 && s.between?.[i - 1]) {
      const step = fill(s.between[i - 1]!.replaceAll('<ws>', paths.cwd));
      const r = Bun.spawnSync(['sh', '-c', step], { cwd: paths.cwd, env: { ...env, PATH: env.PATH ? `${env.PATH}:${baseEnv.PATH}` : baseEnv.PATH } });
      if (r.exitCode !== 0) throw new Error(`${s.name}: between[${i - 1}] failed: ${r.stderr}`);
    }
    const args = runs[i].map((a) => fill(a.replaceAll('<ws>', paths.cwd)));
    if (s.model !== null && !args.includes('-m')) args.push('-m', `${s.name}/${s.model ?? 'm1'}`);
    if (!args.includes('-o') && s.format !== 'settings') args.push('--output-format', s.format ?? 'stream-json');
    const cmd = side === 'zig' ? [binary, ...args] : [process.execPath, join(qcDir, 'packages/cli/bin.ts'), ...args];
    outcomes.push(await runOnce(s, key, cmd, paths, env));
  }
  const norm = (x: string) => x.replaceAll(key, s.name);
  const last = outcomes[outcomes.length - 1];
  return JSON.parse(
    norm(
      JSON.stringify({
        exit: last.exit,
        stdout: (s.format ?? 'stream-json') === 'text' ? plain(outcomes.map((o) => o.stdout).join(''), paths) : outcomes.flatMap((o) => frames(o.stdout, paths, s.unordered)),
        stderr: plain(outcomes.map((o) => o.stderr).join(''), paths),
        requests: mock.requests(key).map((r) => request(r, paths, s.compareTools)),
        opening: (s.format ?? 'stream-json') === 'stream-json' ? opening(outcomes[0].stdout) : [],
      }),
    ),
  );
}

async function runOnce(s: Scenario, key: string, cmd: string[], paths: Paths, env: Record<string, string>) {
  const child = Bun.spawn(cmd, { cwd: paths.cwd, env, stdin: s.stdin === undefined ? 'ignore' : new Blob([s.stdin]), stdout: 'pipe', stderr: 'pipe' });
  const timer = setTimeout(() => child.kill('SIGKILL'), TIMEOUT_MS);
  if (s.signal) {
    void (async () => {
      while (mock.requests(key).length === 0 && child.exitCode === null) await Bun.sleep(20);
      await Bun.sleep(500);
      child.kill(s.signal);
    })();
  }
  const [stdout, stderr] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text()]);
  await child.exited;
  clearTimeout(timer);
  return { exit: child.exitCode ?? (child.signalCode === 'SIGINT' ? 130 : child.signalCode === 'SIGTERM' ? 143 : null), stdout, stderr };
}

function diff(a: any, b: any, path: string, out: string[], allowed: string[] = []) {
  if (allowed.includes(path)) return;
  if (out.length > 12) return;
  if (JSON.stringify(a) === JSON.stringify(b)) return;
  if (Array.isArray(a) && Array.isArray(b)) {
    if (a.length !== b.length) out.push(`${path}: length ${a.length} vs ${b.length}`);
    for (let i = 0; i < Math.max(a.length, b.length); i++) diff(a[i], b[i], `${path}[${i}]`, out, allowed);
    return;
  }
  if (a && b && typeof a === 'object' && typeof b === 'object') {
    for (const k of new Set([...Object.keys(a), ...Object.keys(b)])) diff(a[k], b[k], `${path}.${k}`, out, allowed);
    return;
  }
  const show = (x: any) => (JSON.stringify(x) ?? 'missing').slice(0, 400);
  out.push(`${path}:\n      qc:  ${show(a)}\n      zig: ${show(b)}`);
}

/**
 * The Zig prompt must be QC's prompt minus the lines listed in
 * omitted-prompt-lines.txt, in the same order.
 */
function diffSystem(qc: string[], zig: string[], path: string, out: string[], more: string[] = []) {
  const file = join(import.meta.dir, 'omitted-prompt-lines.txt');
  const omitted = new Set(existsSync(file) ? readFileSync(file, 'utf8').split('\n').filter(Boolean) : []);
  const strip = (blocks: string[]) => blocks.join('\n\n').split('\n').filter((l) => l !== '' && !omitted.has(l) && !more.some((m) => l.startsWith(m)));
  diff(strip(qc), strip(zig), path, out);
}

/** PARITY_EXACT=1: filters are whole names, to split the suite between processes. */
const exact = process.env.PARITY_EXACT === '1';
const selected = scenarios.filter((s) => filters.length === 0 || filters.some((f) => (exact ? s.name === f : s.name.includes(f))));
const dump = process.env.PARITY_DUMP;
if (dump) mkdirSync(dump, { recursive: true });

// ---- results of QC from earlier runs ------------------------------------------

const fixtures = join(import.meta.dir, '../fixtures');
const cacheDir = openCache();

/** A directory for this QC and harness, or null. */
function openCache(): string | null {
  if (process.env.PARITY_CACHE === 'off' || qcSource.id === null) return null;
  const hash = new Bun.CryptoHasher('sha256');
  hash.update(JSON.stringify([qcSource.id, Bun.version, process.platform, process.arch]));
  const add = (file: string) => hash.update(`${file.slice(import.meta.dir.length)}\0`).update(readFileSync(file)).update('\0');
  for (const name of ['run.ts', 'mock.ts', 'normalize.ts', 'sse.ts']) add(join(import.meta.dir, name));
  for (const e of readdirSync(fixtures, { recursive: true, withFileTypes: true }).sort((a, b) => (join(a.parentPath, a.name) < join(b.parentPath, b.name) ? -1 : 1))) {
    if (e.isFile() && !e.parentPath.includes('__pycache__')) add(join(e.parentPath, e.name));
  }
  const dir = join(process.env.PARITY_CACHE ? resolve(process.env.PARITY_CACHE) : join(cacheRoot(), 'parity'), hash.digest('hex').slice(0, 16));
  mkdirSync(dir, { recursive: true });
  return dir;
}

/** A changed scenario needs a new run. */
const cachePath = (s: Scenario) => join(cacheDir!, `${s.name.replace(/[^\w.-]/g, '_')}-${Bun.hash(JSON.stringify(s, (_, v) => (v === undefined ? '<undef>' : v))).toString(16)}.json`);

function cached(s: Scenario): Outcome | null {
  if (!cacheDir) return null;
  try {
    return JSON.parse(readFileSync(cachePath(s), 'utf8').replaceAll('<cached-fixtures>', fixtures));
  } catch {
    return null; // not there
  }
}

async function runQc(s: Scenario): Promise<Outcome> {
  const o = await runSide(s, 'qc');
  // One that went wrong may go better next time.
  if (cacheDir && qcProblems(s, o).length === 0) {
    // Checkouts of this repository share the results. Runs at the same time
    // must not see half a file.
    const tmp = `${cachePath(s)}.${process.pid}`;
    writeFileSync(tmp, JSON.stringify(o).replaceAll(fixtures, '<cached-fixtures>'));
    renameSync(tmp, cachePath(s));
  }
  return o;
}

/** Waits for other full runs. The lock goes away with the process, however it ends. */
async function lockFullRun(): Promise<Database> {
  mkdirSync(cacheRoot(), { recursive: true });
  const db = new Database(join(cacheRoot(), 'parity-full.lock'));
  for (let told = false; ; told = true) {
    try {
      db.exec('BEGIN EXCLUSIVE');
      return db;
    } catch (e: any) {
      if (!String(e.code).startsWith('SQLITE_BUSY')) throw e;
      if (!told) console.log('Waiting for another full parity run to end');
      await Bun.sleep(1000);
    }
  }
}

// ---- the comparison -----------------------------------------------------------

function qcProblems(s: Scenario, qc: Outcome): string[] {
  const problems: string[] = [];
  if (qc.exit !== s.exit) problems.push(`qc exit ${qc.exit}, scenario expects ${s.exit}`);
  if (s.requests !== undefined && qc.requests.length !== s.requests) problems.push(`qc sent ${qc.requests.length} requests, scenario expects ${s.requests}`);
  return problems;
}

function compare(s: Scenario, qc: Outcome, zig: Outcome | null): string[] {
  const problems = qcProblems(s, qc);
  if (!zig) return problems;
  diff(qc.exit, zig.exit, 'exit', problems, s.differs);
  if (s.zigExit !== undefined && zig.exit !== s.zigExit) problems.push(`zig exit ${zig.exit}, scenario expects ${s.zigExit}`);
  diff(qc.opening, zig.opening, 'opening', problems, s.differs);
  diff(qc.stdout, zig.stdout, 'stdout', problems, s.differs);
  diff(qc.stderr, zig.stderr, 'stderr', problems, s.differs);
  const bare = (o: Outcome) => o.requests.map(({ system, mcp_meta_tools, ...rest }) => rest);
  diff(bare(qc), bare(zig), 'request', problems, s.differs);
  if (!s.differs?.includes('request')) {
    for (const [i, z] of zig.requests.entries()) {
      if (z.mcp_meta_tools.length > 0) {
        diff(qc.requests[i]?.mcp_meta_tools ?? [], z.mcp_meta_tools, `request[${i}].mcp_meta_tools`, problems, s.differs);
      }
    }
  }
  if (s.zigCheck) problems.push(...s.zigCheck(zig));
  // One line per conversation is enough.
  const known = new Set<string>();
  for (const [i, r] of qc.requests.entries()) {
    const other = zig.requests[i];
    if (!other || known.has(r.route)) continue;
    known.add(r.route);
    if (s.differs?.includes('system') || s.differs?.includes(`system[${i}]`)) continue;
    diffSystem(r.system, other.system, `system[${i}]`, problems, s.omitted);
  }
  return problems;
}

const lock = filters.length === 0 ? await lockFullRun() : null;
let failed = 0;
let reused = 0;
const queue = [...selected].sort((a, b) => Number(b.slow ?? false) - Number(a.slow ?? false));
const started = Date.now();
await Promise.all(
  Array.from({ length: CONCURRENCY }, async () => {
    for (let s = queue.shift(); s; s = queue.shift()) {
      let problems: string[] = [];
      try {
        const old = binary === '-' ? null : cached(s);
        let qc = old ?? (await runQc(s));
        const zig = binary === '-' ? null : await runSide(s, 'zig');
        problems = compare(s, qc, zig);
        if (old && problems.length > 0) {
          qc = await runQc(s);
          problems = compare(s, qc, zig);
        } else if (old) reused++;
        if (dump) {
          writeFileSync(join(dump, `${s.name}.qc.json`), JSON.stringify(qc, null, 1));
          if (zig) writeFileSync(join(dump, `${s.name}.zig.json`), JSON.stringify(zig, null, 1));
        }
      } catch (e) {
        problems.push(String(e));
      }
      if (problems.length > 0) failed++;
      console.log(`${problems.length === 0 ? 'ok  ' : 'FAIL'} ${s.name}`);
      for (const p of problems) console.log(`    ${p}`);
    }
  }),
);
lock?.close();
socks.stop();
socksAuth.stop();
mock.stop();
// The result first: removing many files can take long on a busy machine.
console.log(`${selected.length - failed}/${selected.length} scenarios match (${Math.round((Date.now() - started) / 1000)}s, ${reused} with kept results of qc)`);
rmSync(root, { recursive: true, force: true });
process.exit(failed === 0 ? 0 : 1);

// Compares the built-in search with ripgrep on real repositories and on a few
// files made for the purpose. Usage: bun tests/diff/rg.ts <diff-probe>
//
// Differences that are accepted are listed in `accepted`, with the reason.
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join } from 'node:path';
import { Probe } from './probe.ts';

if (!Bun.which('rg')) {
  console.error('rg-diff did NOT run: ripgrep is not installed.');
  process.exit(1);
}

interface Request {
  pattern: string;
  mode: 'content' | 'files_with_matches' | 'count';
  glob?: string;
  type?: string;
  before?: number;
  after?: number;
  ignore_case?: boolean;
  only_matching?: boolean;
  multiline?: boolean;
}

const patterns = [
  'TODO', 'import .* from', '^\\s*//', 'func(tion)?\\b', '\\bconst\\b.*=\\s*\\[', '[A-Z]{3,}_[A-Z]+', 'return$', '(foo|bar|baz)', 'a.c', '\\d{4}-\\d\\d-\\d\\d',
  '"[^"]*"', 'x*', '\\}\\s*$', '(?i)license', 'e\\s+t', '[^\\x00-\\x7F]', 'zzzz_not_there', '\\w+@\\w+', '\\.(ts|zig|go)\\b', '^$',
];
const filters: Partial<Request>[] = [{}, { glob: '*.md' }, { glob: '*.{json,toml}' }, { glob: '!*.md' }, { type: 'zig' }, { type: 'ts' }, { glob: 'src/**' }];
const requests: Request[] = [];
patterns.forEach((pattern, i) => {
  requests.push({ pattern, mode: 'files_with_matches', ...filters[i % filters.length] });
  requests.push({ pattern, mode: 'count', ...filters[(i + 1) % filters.length] });
  requests.push({ pattern, mode: 'content', glob: '*.md', before: i % 3, after: i % 2 });
  if (i % 3 === 0) requests.push({ pattern, mode: 'files_with_matches', ignore_case: true });
  if (i % 4 === 0) requests.push({ pattern, mode: 'content', only_matching: true, glob: '*.toml' });
});
for (const pattern of ['\\{\\n', 'a.*?z', '#.*\\n\\n']) {
  requests.push({ pattern, mode: 'content', multiline: true, glob: '*.md' });
  requests.push({ pattern, mode: 'files_with_matches', multiline: true });
}

const small: Record<string, string | Uint8Array> = {
  'crlf.txt': 'one\r\ntwo end\r\nend\r\n',
  'mixed.txt': 'one\ntwo end\r\nend\n',
  'lone-cr.txt': 'one\ntwo\rend\nend\r',
  'no-newline.txt': 'end',
  'empty.txt': '',
  'blank.txt': '\n\n',
  'long.txt': `end ${'x'.repeat(600)}\nend\n`,
  'bom.txt': '\uFEFFend\nx\n',
  'binary-start.bin': new Uint8Array([0, 101, 110, 100, 10]),
  'binary-later.bin': new TextEncoder().encode('end\nmore\n\0end\n'),
  'binary-64k-before.bin': new TextEncoder().encode(`end\n${'a'.repeat(65531)}\0\nend\n`),
  'binary-64k-at.bin': new TextEncoder().encode(`end\n${'a'.repeat(65532)}\0\nend\n`),
  'binary-64k-eof.bin': new TextEncoder().encode(`end\n${'a'.repeat(65532)}\0`),
  'latin.txt': new Uint8Array([101, 110, 100, 0xe9, 10]),
  'cjk.txt': '中文 end\n日本 ende\n',
  '.hidden': 'end\n',
  'ignored.log': 'end\n',
  'kept.log': 'end\n',
  '.ignore': '*.log\n!kept.log\n',
  'dir/.gitignore': '\uFEFF/only-here\nsub/*.tmp\n',
  'dir/only-here': 'end\n',
  'dir/deep/only-here': 'end\n',
  'dir/sub/a.tmp': 'end\n',
  'dir/other/a.tmp': 'end\n',
  'braces.{x}': 'end\n',
  '.git/config': 'end\n',
  '.git/HEAD': 'ref: refs/heads/x\n',
};
const smallRequests: Request[] = ['end', 'end$', '^end', '\\bend\\b', 'e.d', '\\w+ end', '^$', '', 'x', '[^e]nd', 'nd\\s', '[[a-z]&&[^n]]+', '[\\w--e]{1, 2}', '\\b{start}e'].flatMap((pattern) => [
  { pattern, mode: 'content' as const },
  { pattern, mode: 'content' as const, before: 1, after: 1 },
  { pattern, mode: 'files_with_matches' as const },
  { pattern, mode: 'count' as const },
  { pattern, mode: 'content' as const, only_matching: true },
  { pattern, mode: 'content' as const, multiline: true },
  { pattern, mode: 'count' as const, multiline: true },
]);
for (const pattern of ['[^\\n]*end', '[\\n ]end', '[\\x09-\\x0b]']) {
  smallRequests.push(
    { pattern, mode: 'content' },
    { pattern, mode: 'files_with_matches' },
    { pattern, mode: 'count' },
    { pattern, mode: 'content', only_matching: true },
    { pattern, mode: 'content', multiline: true },
  );
}
for (const pattern of ['\\r$', 'end\\r', '[\\r]', '[\\r ]', 'two\\rend']) {
  smallRequests.push(
    { pattern, mode: 'content' },
    { pattern, mode: 'content', before: 1, after: 1 },
    { pattern, mode: 'files_with_matches' },
    { pattern, mode: 'count' },
    { pattern, mode: 'content', only_matching: true },
    { pattern, mode: 'content', multiline: true },
    { pattern, mode: 'count', multiline: true },
  );
}
smallRequests.push(
  { pattern: 'two end\\r\\nend', mode: 'content', multiline: true },
  { pattern: 'two end\\r\\nend', mode: 'content', multiline: true, only_matching: true },
  { pattern: 'two end\\r\\nend', mode: 'count', multiline: true },
);
for (const glob of ['*.{txt}', '*.{txt,log}', '{dir}/**', '*a*i*n*.txt']) smallRequests.push({ pattern: 'end', mode: 'files_with_matches', glob });
// After an empty match the search goes on behind a character, not inside it.
smallRequests.push({ pattern: '\\W*', mode: 'content', only_matching: true, glob: 'cjk.txt' });

/** Reasons to skip a request in a comparison. */
const accepted = (r: Request, file: string): boolean =>
  // UTF-16 files are searched by `rg` after conversion.
  utf16.has(file);
const utf16 = new Set<string>();

async function rg(root: string, r: Request): Promise<Map<string, any>> {
  const baseArgs = ['--hidden', '--max-columns', '500', '--no-messages'];
  for (const d of ['.git', '.svn', '.hg', '.bzr', '.jj', '.sl']) baseArgs.push('--glob', `!${d}`);
  if (r.multiline) baseArgs.push('-U', '--multiline-dotall');
  if (r.ignore_case) baseArgs.push('-i');
  if (r.mode === 'files_with_matches') baseArgs.push('-l');
  if (r.mode === 'count') baseArgs.push('-c', '-H');
  if (r.mode === 'content') baseArgs.push('--json', '-n');
  if (r.before) baseArgs.push('-B', String(r.before));
  if (r.after) baseArgs.push('-A', String(r.after));
  baseArgs.push('-e', r.pattern);
  if (r.type) baseArgs.push('--type', r.type);
  if (r.glob) baseArgs.push('--glob', r.glob);
  const run = async (args: string[]) => {
    const child = Bun.spawn(['rg', ...args, '--', '.'], { cwd: root, stdout: 'pipe', stderr: 'pipe', env: { ...process.env, RIPGREP_CONFIG_PATH: '' } });
    const [text, err] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text()]);
    const code = await child.exited;
    return { code, text, err };
  };
  let res = await run(['--crlf', ...baseArgs]);
  if (!r.multiline && res.code === 2 && /^(?:rg: )?the literal "\\r" is not allowed in a regex$/m.test(res.err)) {
    res = await run(baseArgs);
  }
  const text = res.text;
  const out = new Map<string, any>();
  // `--crlf` also ends the lines of the output with CRLF.
  const clean = (p: string) => p.replace(/^\.\//, '').replace(/\r$/, '');
  for (const line of text.split('\n').filter(Boolean)) {
    if (r.mode === 'files_with_matches') out.set(clean(line), 1);
    else if (r.mode === 'count') out.set(clean(line.slice(0, line.lastIndexOf(':'))), Number(line.slice(line.lastIndexOf(':') + 1)));
    else {
      const e = JSON.parse(line);
      if (e.type !== 'match' && e.type !== 'context') continue;
      const get = (x: any) => x.text ?? Buffer.from(x.bytes, 'base64').toString('utf8');
      const file = clean(get(e.data.path));
      const list = out.get(file) ?? [];
      out.set(file, list);
      const body = get(e.data.lines).replace(/\r?\n$/, '');
      const clip = (s: string) => (s.length > 500 ? `[Omitted long ${e.type === 'match' ? 'matching' : 'context'} line]` : s);
      if (r.only_matching && e.type === 'match') {
        const bytes = Buffer.from(body);
        for (const m of e.data.submatches) {
          const raw = get(m.match);
          if (raw === '') continue;
          const startLine = e.data.line_number + bytes.subarray(0, m.start).toString().split('\n').length - 1;
          const parts = raw.split('\n');
          parts.forEach((p: string, i: number) => {
            if (p.length > 0) list.push([startLine + i, 'match', clip(p.replace(/\r$/, ''))]);
          });
        }
      } else body.split('\n').forEach((s: string, i: number) => list.push([e.data.line_number + i, e.type, clip(s.replace(/\r$/, ''))]));
    }
  }
  // `-o` leaves files with only empty matches out.
  for (const [k, v] of out) if (Array.isArray(v) && v.length === 0) out.delete(k);
  return out;
}

const fixture = mkdtempSync(join(tmpdir(), 'qz-rg-'));
for (const [name, body] of Object.entries(small)) {
  mkdirSync(join(fixture, name, '..'), { recursive: true });
  writeFileSync(join(fixture, name), body);
}
const projects = ['qodercli', 'oi', 'fx'].map((n) => join(homedir(), 'Projects', n)).filter(existsSync);
let compared = 0;
let failed = 0;
const slow: string[] = [];
const started = Date.now();

async function compare(root: string, list: Request[]) {
  const probe = new Probe(process.argv[2]);
  let zigMs = 0;
  let rgMs = 0;
  for (const r of list) {
    const before = performance.now();
    const want = await rg(root, r);
    rgMs += performance.now() - before;
    const got = await probe.ask({ root, home: homedir(), ...r });
    zigMs += got.ms;
    compared++;
    const have = new Map<string, any>((got.files ?? []).map((f: any) => [f.path, r.mode === 'content' ? f.lines : r.mode === 'count' ? f.count : 1]));
    const problems: string[] = [];
    if (got.failed) problems.push(`${got.failed}: ${got.problem}`);
    for (const file of new Set([...want.keys(), ...have.keys()])) {
      if (accepted(r, file)) continue;
      const [a, b] = [JSON.stringify(want.get(file)), JSON.stringify(have.get(file))];
      if (a !== b) problems.push(`${file}\n      rg:  ${(a ?? 'nothing').slice(0, 200)}\n      zig: ${(b ?? 'nothing').slice(0, 200)}`);
    }
    if (problems.length > 0) {
      failed++;
      console.log(`FAIL ${root} ${JSON.stringify(r)}`);
      for (const p of problems.slice(0, 4)) console.log(`    ${p}`);
      if (problems.length > 4) console.log(`    and ${problems.length - 4} more`);
    }
  }
  probe.close();
  slow.push(`${root}: rg ${Math.round(rgMs)} ms, zig ${Math.round(zigMs)} ms for ${list.length} searches`);
}

await Promise.all([compare(fixture, smallRequests), ...projects.map((p) => compare(p, requests))]);
rmSync(fixture, { recursive: true, force: true });
for (const s of slow) console.log(s);
console.log(`${compared - failed}/${compared} searches match (${Math.round((Date.now() - started) / 1000)}s)`);
process.exit(failed === 0 ? 0 : 1);

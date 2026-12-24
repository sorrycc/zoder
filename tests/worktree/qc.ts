// 05 §13.14, number 18: QC cleans up old worktrees of agents, also those of
// other programs with such names. It must leave ours alone. Needs its source:
//
//   zig build worktree-probe && bun tests/worktree/qc.ts
//
// QC_DIR points at the checkout, which is only read.
import { spawn, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, utimesSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const base = realpathSync(mkdtempSync(join(tmpdir(), 'qz-worktree-qc-')));
const repo = join(base, 'repo');
const probe = resolve(import.meta.dir, '../../zig-out/bin/worktree-probe');
for (const name of Object.keys(process.env)) if (name.startsWith('GIT_')) delete process.env[name];
Object.assign(process.env, {
  HOME: join(base, 'home'),
  GIT_CONFIG_GLOBAL: join(base, 'gitconfig'),
  GIT_CONFIG_NOSYSTEM: '1',
  QODER_CONFIG_DIR: join(base, 'home/.qoder'),
  BRAND_NAME: 'Qoder',
  BRAND_USER_CONFIG_DIR_NAME: '.qoder',
  BRAND_PROJECT_CONFIG_DIR_NAME: '.qoder',
  BRAND_ENV_PREFIX: 'QODER_',
  BRAND_FIXED_ENV_PREFIX: 'QODER_',
});
const run = (cmd: string, ...args: string[]): string => {
  const r = spawnSync(cmd, args, { cwd: repo, encoding: 'utf8' });
  if (r.status !== 0) throw new Error(`${cmd} ${args.join(' ')}: ${r.stderr}${r.stdout}`);
  return r.stdout;
};
const root = (out: string) => /^root=(.*)$/m.exec(out)![1];
let failed = 0;
const is = (what: string, good: boolean) => {
  if (!good) failed++;
  console.log(`${good ? 'ok  ' : 'FAIL'} ${what}`);
};

try {
  for (const dir of ['repo', 'home']) mkdirSync(join(base, dir));
  writeFileSync(process.env.GIT_CONFIG_GLOBAL!, '[user]\n\tname = t\n\temail = t@example.com\n[init]\n\tdefaultBranch = main\n');
  run('git', 'init', '-q', '.');
  writeFileSync(join(repo, '.gitignore'), '.qoder/\n');
  run('git', 'add', '.');
  run('git', 'commit', '-qm', 'one');
  // Changes that are committed count for QC as long as nobody has them.
  run('git', 'clone', '-q', '--bare', '.', join(base, 'origin.git'));
  run('git', 'remote', 'add', 'origin', join(base, 'origin.git'));
  run('git', 'fetch', '-q', 'origin');

  const clean = root(run(probe, 'create', repo, 'a0000000000000001', 's'));
  const dirty = root(run(probe, 'create', repo, 'a0000000000000002', 's'));
  writeFileSync(join(dirty, 'new'), 'x');
  const holder = spawn(probe, ['hold', repo, 'a0000000000000003', 's'], { cwd: repo, stdio: ['pipe', 'pipe', 'inherit'] });
  const used = root(await new Promise<string>((done) => holder.stdout.once('data', (d) => done(String(d)))));
  // One without an owner shows that the cleanup works at all.
  const theirs = join(repo, '.qoder/worktrees/agent-qc-aaaaaaaa');
  run('git', 'worktree', 'add', '-q', '-b', 'worktree-agent-qc-aaaaaaaa', theirs);

  const old = new Date(Date.now() - 72 * 3_600_000);
  for (const dir of [clean, dirty, used, theirs]) utimesSync(dir, old, old);
  const qc = process.env.QC_DIR ?? join(homedir(), 'Projects/qodercli');
  const { cleanupStaleAgentWorktrees } = await import(join(process.env.QC_DIR ?? qc, 'packages/core/src/services/worktreeService.ts'));
  const removed = await cleanupStaleAgentWorktrees(new Date(Date.now() - 24 * 3_600_000), repo);

  is('QC removed the one without an owner, and nothing else', removed === 1 && !existsSync(theirs));
  is('one in use is kept', existsSync(used));
  is('one with changes is kept', existsSync(join(dirty, 'new')));
  is('one whose agent ended is kept', existsSync(clean));
  is('all are registered', run('git', 'worktree', 'list').split('\n').filter((l) => l.includes('agent-general-purpose')).length === 3);
  holder.stdin.end();
  await new Promise((done) => holder.once('exit', done));
  is('ours can still be removed', run(probe, 'remove', clean, 's').trim() === 'removed');
} finally {
  rmSync(base, { recursive: true, force: true });
}
process.exit(failed === 0 ? 0 : 1);

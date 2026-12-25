// Which QC the tests compare with: the commit in QC_COMMIT, in a copy that no
// other work changes. The copy is made once from the repository QC_REPO
// (default ~/Projects/qodercli), which is only read, and kept in
// ~/.cache/zoder. QC_DIR=<checkout> uses that checkout as it is instead.
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';

export interface Checkout {
  dir: string;
  /** What its results depend on; null when nobody can tell, as with local changes. */
  id: string | null;
}

export const cacheRoot = () => join(process.env.XDG_CACHE_HOME || join(homedir(), '.cache'), 'zoder');

function run(cmd: string, args: string[]): string {
  const r = spawnSync(cmd, args, { encoding: 'utf8', maxBuffer: 1 << 28 });
  if (r.status !== 0) throw new Error(`${cmd} ${args.join(' ')}: ${r.stderr || r.error}`);
  return r.stdout.trim();
}

/** Call it before anything changes HOME. */
export function qcCheckout(): Checkout {
  if (process.env.QC_DIR) {
    const dir = resolve(process.env.QC_DIR);
    const head = spawnSync('git', ['-C', dir, 'rev-parse', 'HEAD'], { encoding: 'utf8' });
    const status = spawnSync('git', ['-C', dir, 'status', '--porcelain'], { encoding: 'utf8' });
    const clean = head.status === 0 && status.status === 0 && status.stdout === '';
    return { dir, id: clean ? `${head.stdout.trim()} ${dir}` : null };
  }
  const commit = readFileSync(join(import.meta.dir, 'QC_COMMIT'), 'utf8').trim();
  if (!/^[0-9a-f]{40}$/.test(commit)) throw new Error('QC_COMMIT must be a full commit id');
  const dir = join(cacheRoot(), `qc-${commit.slice(0, 12)}`);
  if (!existsSync(dir)) create(commit, dir);
  return { dir, id: commit };
}

function create(commit: string, dir: string) {
  const repo = resolve(process.env.QC_REPO ?? join(homedir(), 'Projects/qodercli'));
  console.error(`Copying qodercli ${commit.slice(0, 12)} from ${repo} to ${dir}`);
  mkdirSync(dirname(dir), { recursive: true });
  const tmp = mkdtempSync(`${dir}.tmp-`);
  try {
    const tar = `${tmp}.tar`;
    try {
      run('git', ['-C', repo, 'archive', '--format=tar', '-o', tar, commit]);
      run('tar', ['-xf', tar, '-C', tmp]);
    } finally {
      rmSync(tar, { force: true });
    }
    // What git does not have. Copied, not linked: links between the packages
    // are relative, and through a link they would lead to the sources of today.
    const clone = process.platform === 'darwin' ? ['-Rc'] : ['-R', '--reflink=auto'];
    const packages = readdirSync(join(tmp, 'packages')).map((name) => join('packages', name));
    for (const rel of ['node_modules', ...packages.flatMap((p) => [join(p, 'node_modules'), join(p, 'src/generated')])]) {
      if (!existsSync(join(repo, rel)) || existsSync(join(tmp, rel))) continue;
      mkdirSync(dirname(join(tmp, rel)), { recursive: true });
      run('cp', [...clone, join(repo, rel), join(tmp, rel)]);
    }
    try {
      renameSync(tmp, dir);
    } catch (e) {
      if (!existsSync(dir)) throw e; // else another run was faster
    }
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

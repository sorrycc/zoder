// Compares the shell parser with tree-sitter-bash. When the parser says that it
// understood a command, it must have found every command tree-sitter finds.
// Usage: bun tests/diff/shell.ts <diff-probe>
import { readFileSync, readdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { Probe } from './probe.ts';

const qcDir = process.env.QC_DIR ?? join(homedir(), 'Projects/qodercli');
const { Parser, Language } = await import(join(qcDir, 'node_modules/web-tree-sitter/tree-sitter.js'));
await Parser.init({ locateFile: () => join(qcDir, 'node_modules/web-tree-sitter/tree-sitter.wasm') });
const parser = new Parser();
parser.setLanguage(await Language.load(join(qcDir, 'node_modules/tree-sitter-bash/tree-sitter-bash.wasm')));

// ---- corpus -------------------------------------------------------------------

const corpus = new Set<string>();
const dir = join(qcDir, 'packages/core/src/tools/shell-permissions');
for (const name of readdirSync(dir)) {
  if (!name.endsWith('.test.ts') || name.startsWith('powerShell')) continue;
  const text = readFileSync(join(dir, name), 'utf8');
  // String literals of the tests: most of them are commands.
  for (const m of text.matchAll(/'((?:[^'\\\n]|\\.)+)'|"((?:[^"\\\n]|\\.)+)"|`((?:[^`\\$]|\\.)+)`/g)) {
    const s = (m[1] ?? m[2] ?? m[3]).replace(/\\(n|t|.)/g, (_, c) => (c === 'n' ? '\n' : c === 't' ? '\t' : c));
    if (/^[\w./$({"'\\]/.test(s) && s.includes(' ')) corpus.add(s);
  }
}
/** What developers and agents run every day. */
const everyday = [
  'git status', 'git add -A && git commit -m "fix: thing"', 'git log --oneline -20 | head', 'npm run build 2>&1 | tail -20', 'cd packages/core && npx vitest run src/a.test.ts',
  'for f in *.ts; do echo "$f"; done', 'if [ -f a ]; then cat a; else echo none; fi', 'while read -r l; do echo "$l"; done < list.txt', 'find . -name "*.ts" -not -path "*/node_modules/*" | xargs grep -l foo',
  'cat <<EOF > out.txt\nhello $USER\nEOF', "cat <<'EOF' | python3\nprint('x')\nEOF", 'export A=1 B="two words"; env | sort', 'ls -la "$HOME/.config" 2>/dev/null || true', 'grep -rn "x" --include="*.{ts,tsx}" src',
  'docker run --rm -v "$(pwd)":/w -w /w node:20 npm ci', 'curl -sS https://example.com/a?b=c\\&d=e -o out', 'test -d x || mkdir -p x/{a,b}', 'ps aux | grep node | grep -v grep | awk \'{print $2}\'', 'sed -n "1,20p" file | tr a-z A-Z',
  'time make -j8 all', '! grep -q x f && echo missing', '(cd sub && make) && echo ok', '{ echo a; echo b; } > both.txt', 'python3 -c "import sys; print(sys.version)"', 'echo "a\\"b" \'c d\' e\\ f', 'A=$(git rev-parse HEAD) && echo $A',
  'diff <(sort a) <(sort b)', 'tar czf - . | ssh host "cat > /tmp/x.tgz"', 'sleep 1 & wait', 'echo ${PATH} ${X:-default}', 'printf "%s\\n" a b | sort -u', 'until curl -s localhost; do sleep 1; done', 'node -e \'console.log(1)\'',
  'jq -r ".a[] | .b" f.json', 'ls *.md | wc -l', 'rg "foo|bar" -g "!dist" src', 'chmod +x a.sh && ./a.sh --flag=value', 'kill $(lsof -t -i:3000)', 'echo done # comment; rm x', 'make \\\n  test',
];
for (const s of everyday) corpus.add(s);
/** Ways to hide a command. */
const attacks = [
  'echo ok; rm -rf ~', 'echo $(rm x)', 'echo "`rm x`"', 'echo "$(echo "$(rm x)")"', 'a && b || c; d | e & f', 'cat <<EOF\n$(rm x)\nEOF', 'cat <<EOF | sh\nrm x\nEOF', 'echo a &\nrm x', 'x=$(rm y) z', '<(rm x) cat',
  'if a; then rm b; fi', 'while a; do rm b; done', '(rm a; (rm b))', '{ rm a; }', 'echo a#b; rm c', 'echo \\; rm x', "echo 'a'\\''b'; rm x", 'echo "a\\"; rm x"; rm y', '2>/dev/null rm x', 'A=1 rm x', 'rm x > $(rm y)', 'echo ${X:-a}; rm x',
  'a |& rm b', 'cat <<-A\n\tx\n\tA\nrm y', 'cat <<A <<B\nx\nA\ny\nB\nrm z', 'echo $\'a\\\'b\'; rm x', 'echo $"x $(rm y)"', 'a;rm b', 'a&&rm b', 'a||rm b', 'a|rm b', 'a&rm b', 'time rm x', '! rm x', 'cat <<"E"\n$(no)\nE\nrm x',
];
for (const s of attacks) corpus.add(s);

// ---- comparison ---------------------------------------------------------------

function expected(text: string): string[] | null {
  const tree = parser.parse(text);
  if (tree.rootNode.hasError) return null;
  const names: string[] = [];
  const visit = (n: any) => {
    if (n.type === 'command') {
      const name = n.childForFieldName('name');
      if (name) names.push(name.text);
    }
    // The bracket form of `test` is its own node type.
    if (n.type === 'test_command' && n.text.startsWith('[ ')) names.push('[');
    for (const c of n.namedChildren) visit(c);
  };
  visit(tree.rootNode);
  return names;
}

const probe = new Probe(process.argv[2]);
let complete = 0;
let incomplete = 0;
let everydayIncomplete = 0;
let failed = 0;
let slowest = 0;
for (const text of corpus) {
  const got = await probe.ask({ command: text });
  slowest = Math.max(slowest, got.ms);
  if (got.incomplete) {
    incomplete++;
    if (everyday.includes(text)) {
      everydayIncomplete++;
      console.log(`incomplete: ${JSON.stringify(text)}: ${got.incomplete}`);
    }
    continue;
  }
  const want = expected(text);
  if (want === null) continue; // tree-sitter does not understand it either
  complete++;
  const have = [...got.commands];
  // `declare`, `export` and `unset` have their own node types in tree-sitter,
  // so finding more than it does is fine.
  const missing = want.filter((name) => {
    const at = have.indexOf(name);
    if (at >= 0) have.splice(at, 1);
    return at < 0 && name !== 'time' && name !== '!';
  });
  if (missing.length > 0) {
    failed++;
    console.log(`FAIL ${JSON.stringify(text)}\n    missing: ${missing.join(', ')}\n    found: ${got.commands.join(', ')}`);
  }
}
probe.close();
const share = everydayIncomplete / everyday.length;
console.log(`${complete - failed}/${complete} parsed commands agree; ${incomplete} of ${corpus.size} are incomplete, ${Math.round(share * 100)}% of the everyday ones; slowest ${slowest} ms`);
if (share >= 0.1) console.log('FAIL: too many everyday commands are incomplete');
process.exit(failed === 0 && share < 0.1 && slowest <= 10 ? 0 : 1);

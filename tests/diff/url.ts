// Compares zoder's URL parser and redirect resolver (`src/base/web_url.zig`,
// `src/base/idna.zig`) against WHATWG `new URL` over a generated corpus
// covering IPv4/IPv6 forms, many Unicode scripts, Bidi rules, joiners,
// look-alikes, special-scheme slashes/backslashes/tabs, paths, ports, schemes,
// and relative redirects.
//
// Usage: bun tests/diff/url.ts <diff-probe>
import { Probe } from './probe.ts';

function normalizePercentHex(s: string): string {
  return s.replace(/%[0-9a-fA-F]{2}/g, (m) => m.toUpperCase());
}

function stripFragment(href: string): string {
  const hash = href.indexOf('#');
  return hash >= 0 ? href.slice(0, hash) : href;
}

// ---- corpus generation -------------------------------------------------------

const parseCases = new Set<string>();
const add = (...urls: string[]) => {
  for (const u of urls) parseCases.add(u);
};

// 1. IPv4 canonicalization & invalid IPv4-like hosts
add(
  'https://8.8.8.8/',
  'https://0x8.0x8.0x8.0x8/',
  'https://0X8.0x08.0X008.8/',
  'https://8.8.2056/',
  'https://8.526344/',
  'https://134744072/',
  'https://0x08080808/',
  'https://010.010.010.010/',
  'https://01002004010/',
  'https://8.8.8.8./',
  'https://8.8.8.8../',
  'https://8.8.8.8.:443/',
  'https://\uFF18.\uFF18.\uFF18.\uFF18/',
  'https://\uFF10\uFF58\uFF18.\uFF18.\uFF18.\uFF18/',
  'https://\uFF10\uFF11\uFF10.\uFF10\uFF11\uFF10.\uFF10\uFF11\uFF10.\uFF10\uFF11\uFF10/',
  'https://127\u30020\u30020\u30021/',
  'https://%30%78%38.%38.%38.%38/',
  'https://%31%32%37.0.0.1/',
  'https://0x/',
  'https://0X/',
  'https://0x8./',
  'https://0/',
  'https://0./',
  'https://0.0.0.0/',
  'https://4294967295/',
  'https://4294967296/',
  'https://1.16777215/',
  'https://1.16777216/',
  'https://1.2.65535/',
  'https://1.2.65536/',
  'https://000000000000000000000000000000010.8.8.8/',
  'https://0x00000000000000000000000008.8.8.8/',
  'https://198.18.0.1/',
  'https://198.18.1/',
  'https://0306.022.0.1/',
  'https://198.18.0.1./',
  // Invalid IPv4-like hosts that WHATWG new URL rejects
  'https://1.2.3.256/',
  'https://256.0.0.1/',
  'https://0x100.1/',
  'https://foo.1/',
  'https://foo.0x1/',
  'https://foo.0X/',
  'https://foo.01/',
  'https://foo.09/',
  'https://foo.01./',
  'https://www.127.0.0.1/',
  'https://1.2.3.4.5/',
  'https://08.0.0.1/',
  'https://09.0.0.1/',
  'https://1..2/',
  'https://1.2.3./',
  'https://1.2..3/',
  'https://./',
  'https://../',
);

// Programmatically sweep IPv4 encodings (decimal, hex, octal, 1/2/3/4 parts, trailing dot)
for (const [a, b, c, d] of [
  [8, 8, 8, 8],
  [127, 0, 0, 1],
  [10, 0, 0, 1],
  [169, 254, 169, 254],
  [192, 168, 1, 1],
  [198, 18, 0, 5],
  [255, 255, 255, 255],
]) {
  const n32 = (((a * 256 + b) * 256 + c) * 256 + d) >>> 0;
  const n24 = (b * 256 + c) * 256 + d;
  const n16 = c * 256 + d;
  add(
    `https://${a}.${b}.${c}.${d}/`,
    `https://${a}.${b}.${c}.${d}./`,
    `https://0x${a.toString(16)}.0x${b.toString(16)}.0x${c.toString(16)}.0x${d.toString(16)}/`,
    `https://0${a.toString(8)}.0${b.toString(8)}.0${c.toString(8)}.0${d.toString(8)}/`,
    `https://${a}.${b}.${n16}/`,
    `https://${a}.${n24}/`,
    `https://${n32}/`,
    `https://0x${n32.toString(16)}/`,
    `https://0${n32.toString(8)}/`,
  );
}

// 2. IPv6 canonicalization & invalid IPv6
add(
  'https://[::]/',
  'https://[0:0:0:0:0:0:0:0]/',
  'https://[::1]/',
  'https://[0:0:0:0:0:0:0:1]/',
  'https://[0001::0002]/',
  'https://[2001:0db8:0000:0000:0000:ff00:0042:8329]/',
  'https://[2001:DB8:0:0:0:FF00:42:8329]/',
  'https://[1:0:0:2:0:0:0:3]/',
  'https://[1:0:0:2:0:0:3:4]/',
  'https://[1:0:2:0:3:0:4:5]/',
  'https://[1::]/',
  'https://[::ffff:198.18.0.1]/',
  'https://[::FFFF:127.0.0.1]/',
  'https://[::1.2.3.4]/',
  'https://[1:2:3:4:5:6:1.2.3.4]/',
  'https://[::ffff:c612:1]:8443/p',
  // Invalid IPv6
  'https://[]/',
  'https://[::1/',
  'https://[:1::]/',
  'https://[1::2::3]/',
  'https://[00001::2]/',
  'https://[1:2:3:4:5:6:7:8:9]/',
  'https://[1:2:3:4:5:6:7]/',
  'https://[::01.2.3.4]/',
  'https://[::1.2.3.256]/',
  'https://[1:2:3:4:5:6:7:1.2.3.4]/',
  'https://[fe80::1%eth0]/',
  'https://[fe80::1%25eth0]/',
  'https://[1:]/',
  'https://[1:2:3:4:5:6:7:8:]/',
  'https://[gggg::1]/',
);

// 3. IDNA across scripts, Bidi, joiners, combining marks, look-alikes, and ACE labels
const idnaHosts = [
  // Latin / European
  'example.com',
  'Example.COM',
  'MÜLLER.de',
  'bücher.example',
  'bu\u0308cher.example',
  'straße.de',
  'xn--strae-oqa.de',
  'xn--bcher-kva.example',
  'XN--R8JZ45G.JP',
  'faß.de',
  'café.fr',
  'łódź.pl',
  'český.cz',
  'İstanbul.tr',
  // Greek
  'βόλος.gr',
  'παράδειγμα.δοκιμή',
  'ς.com',
  // Cyrillic (valid + homographs)
  'пример.испытание',
  'яндекс.рф',
  '\u0435xample.com',
  'nod\u0435js.org',
  // CJK & Hangul
  '例え.jp',
  'www.例え.jp',
  '中文.example.com',
  '한국어.kr',
  '도메인.테스트',
  // Hebrew (RTL)
  'ישראל.com',
  'xn--4dbrk0ce.com',
  'שלום.co.il',
  'א1.com',
  'א-א.com',
  'א\u05B0.com',
  'א\u05F3.com',
  'a1.ישראל',
  'xn--4dbrk0ce.com.',
  // Arabic & Persian (RTL + digits + ZWNJ)
  'مثال.إختبار',
  'xn--mgbh0fb.xn--kgbechtv',
  'موقع.وزارة-الاتصالات.مصر',
  'ب\u0660.com',
  'ب\u06F0.com',
  'ب\u200Cب.com',
  'می\u200Cخواهم.ir',
  'ب\u064E\u200C\u064Eب.com', // Transparent combining marks around ZWNJ
  'تست\u200Cها.ir',
  // Other RTL scripts (Syriac, Thaana, NKo, Adlam)
  '\u0710\u0712.com', // Syriac
  '\u0780\u0781.com', // Thaana
  '\u07CA\u07CB.com', // NKo
  '\u{1E922}\u{1E923}.com', // Adlam
  // South & Southeast Asian + Virama joiners (Devanagari, Sinhala, Bengali, Tamil, Thai)
  '\u0D9A\u0DCA\u200D\u0DBB.com', // Sinhala Virama + ZWJ
  '\u0915\u094D\u200D\u0915.com', // Devanagari Virama + ZWJ
  '\u0915\u094D\u200C\u0915.com', // Devanagari Virama + ZWNJ
  'उदाहरण.परीक्षा',
  'বাংলা.com',
  'தமிழ்.com',
  'ไทย.com',
  // Armenian, Georgian, Ethiopic, Cherokee, Mongolian
  'հայ.com',
  'საქართველო.ge',
  'ኢትዮጵያ.com',
  'ᏣᎳᎩ.com',
  '\u1820\u200C\u1820.com', // Mongolian LTR Dual-joining + ZWNJ
  // Mixed-direction Bidi violations (Unicode & punycode, single & multi-label)
  'aישראל.com',
  'ישראלa.com',
  '1ישראל.com',
  '1a.ישראל',
  '-a.ישראל',
  'a-.ישראל',
  '123.ישראל',
  'xn--4dbrk0ce.1a',
  'xn--a-zhc.com',
  'ب\u0660\u06F0.com',
  'ب\u06601.com',
  '-א.com',
  'א-.com',
  'a\u05F3.com',
  // Invalid joiners
  'a\u200Cb.com',
  'a\u200Db.com',
  'docs\u200C.python.org',
  'docs\u200D.python.org',
  '\u0627\u200C\u0628.com', // Right-joining Alef before ZWNJ
  '\u0628\u200C.com',
  '\u200C\u0628.com',
  '\u0628\u200D\u0628.com', // ZWJ without Virama
  // Leading combining marks
  '\u0301a.com',
  'a.\u0301b.com',
  '\u05B0א.com',
  // Look-alikes, label separators, ignored, and disallowed
  'docs\u3002python\u3002org',
  'example\uFF0Ecom',
  'example\uFF61com',
  'localhost\u3002',
  '\uFF24\uFF2F\uFF23\uFF33.python.org',
  '\u24DB\u24DE\u24D2\u24D0\u24DB\u24D7\u24DE\u24E2\u24E3',
  'local\u00ADhost',
  'docs.python.org\u200B',
  '127\u20240\u20240\u20241',
  'a\uFF0Fb.com',
  'a\uFF20b.com',
  // ACE / Punycode edge cases
  'xn--',
  'xn--a',
  'xn--localhost',
  'xn--127001-',
  'xn--b\u00FCcher.example',
  'xn--xn--tda.example',
  'xn--a-0ea.example',
  '--a.com',
  'ab--cd.com',
  // Forbidden ASCII & percent escapes in host
  'ex ample.com',
  'a%20b.com',
  'a%2fb.com',
  'a%40b.com',
  'a%25b.com',
  'a%zz.com',
  'a%2.com',
  '%6c%6f%63%61%6c%68%6f%73%74',
  'ex\x00ample.com',
  'ex\x01ample.com',
  'ex\x7fample.com',
];
for (const h of idnaHosts) add(`https://${h}/`);

// Deterministic sweep over sampled Unicode code points across scripts,
// combining marks, RTL blocks, look-alikes, and pair combinations.
const sweepRanges: [number, number, number][] = [
  [0x0080, 0x02ff, 3], // Latin-1, Latin Extended, IPA, Spacing Modifiers
  [0x0300, 0x052f, 4], // Combining Diacritics, Greek, Cyrillic
  [0x0530, 0x07ff, 3], // Armenian, Hebrew, Arabic, Syriac, Thaana, NKo
  [0x0900, 0x0dff, 7], // Devanagari, Bengali, Gurmukhi, Gujarati, Tamil, Sinhala
  [0x1800, 0x18af, 5], // Mongolian
  [0x2000, 0x206f, 1], // General Punctuation (all format/joiner/dot look-alikes)
  [0x2460, 0x24ff, 4], // Enclosed Alphanumerics
  [0x3000, 0x30ff, 5], // CJK Symbols, Hiragana, Katakana
  [0xfb00, 0xfeff, 11], // Alphabetic/Arabic Presentation Forms, Variation Selectors
  [0xff00, 0xffef, 3], // Halfwidth and Fullwidth Forms
  [0x1e900, 0x1e95f, 3], // Adlam (SMP RTL)
];
for (const [lo, hi, step] of sweepRanges) {
  for (let cp = lo; cp <= hi; cp += step) {
    const ch = String.fromCodePoint(cp);
    add(`https://q${ch}q.com/`, `https://\u05D0${ch}\u05D0.com/`);
  }
}

// 4. Special-scheme slashes, backslashes, tabs/CR/LF, C0 controls
add(
  'https:docs.python.org/',
  'https:docs.python.org/3/',
  'https:docs.python.org?q=1',
  'https:docs.python.org#frag',
  'https:/docs.python.org/',
  'https:///docs.python.org/',
  'https:\\docs.python.org\\a',
  'https:\\\\docs.python.org\\a',
  'https:/\\docs.python.org\\a',
  'https:\\/docs.python.org/a',
  'http:example.com/p',
  'https://example.com\\@evil.com/',
  'https://example.com\\a?b\\c#d',
  'https://docs.\tpython.org/',
  'https://docs.\npython.org/',
  'https://docs.\rpython.org/',
  'ht\ttps://docs.python.org/',
  'https://docs.python.org:4\t43/',
  'https://docs.python.org/a\tb\nc\rd',
  ' \t\r\nhttps://example.com/a \t\r\n',
  '\x01https://example.com/\x1f',
  'https://example.com/a\x00b',
  'https://example.com/a\x01b',
  'https://example.com/a\x7fb',
  'https://example.com/?a=\x00b',
  'https://example.com/?a=\x7fb',
  'https:',
  'https:/',
  'https://',
  'https:\\\\',
  '',
  '   ',
  'not-a-url',
);

// 5. Paths, double slashes, dot segments, and query encoding
add(
  'https://github.com//QwenLM/x',
  'https://github.com///QwenLM/x',
  'https://github.com/QwenLM//x',
  'https://github.com/QwenLM/x',
  'https://github.com/a/../QwenLM/x',
  'https://github.com//a/../QwenLM/x',
  'https://github.com/./QwenLM/x',
  'https://github.com/QwenLM/%2e%2e/Other',
  'https://example.com',
  'https://example.com/',
  'https://example.com/.',
  'https://example.com/..',
  'https://example.com/a/.',
  'https://example.com/a/..',
  'https://example.com/a/b/..',
  'https://example.com/a/b/../',
  'https://example.com//.',
  'https://example.com//..',
  'https://example.com//a/..',
  'https://example.com//a/../b',
  'https://example.com/a/./b',
  'https://example.com/a/%2e/b',
  'https://example.com/a/%2E/b',
  'https://example.com/a/%2e%2e/b',
  'https://example.com/a/%2E./b',
  'https://example.com/a/.%2e/b',
  'https://example.com/a\\..\\b',
  'https://example.com/a b?c=d e#frag 1',
  'https://example.com/文档?q=测试',
  'https://example.com/a%20b?c=%20d',
  'https://example.com/a%2fb?c=%2fd',
  'https://example.com/a%zzb?c=%zzd',
  'https://example.com/a^b`c{d}e<f>g"h',
  "https://example.com/?a^b`c{d}e<f>g\"h'i",
  'https://example.com/?',
  'https://example.com/#',
);

// 6. Ports & schemes
add(
  'https://example.com:/',
  'https://example.com:0/',
  'https://example.com:80/',
  'http://example.com:80/',
  'http://example.com:080/',
  'https://example.com:443/',
  'https://example.com:00443/',
  'http://example.com:443/',
  'https://example.com:65535/',
  'https://example.com:65536/',
  'https://example.com:+80/',
  'https://example.com:-1/',
  'https://example.com:8_0/',
  'https://example.com:abc/',
  'ftp://example.com/',
  'FTP://例え.jp/file',
  'ftp:example.com/',
  'ftp://',
  'ftp://ex ample.com/',
  'ftp://user:pass@example.com:21/',
  'ftp://1.2.3.256/',
  'ftp://foo.1/',
  'ftp://a%20b.com/',
  'ws://example.com/',
  'ws://example.com:8080/',
  'ws://1.2.3.256/',
  'ws://[::1/',
  'wss://example.com/',
  'custom://example.com/a',
  'custom://[::1]:8080/a',
  'custom://a%20b.com/',
  'custom://a[b/',
  'custom://example.com:99999/',
  'custom:///',
  'file:///etc/passwd',
  'javascript:alert(1)',
  'mailto:user@example.com',
  'data:text/plain,hi',
);

// 7. Relative redirect resolution cases
const resolveCases: [string, string][] = [
  ['https://example.com/dir/page?x=1', '/next'],
  ['https://example.com/dir/page?x=1', 'rel/path'],
  ['https://example.com/dir/page?x=1', './same'],
  ['https://example.com/dir/page?x=1', '../up'],
  ['https://example.com/dir/page?x=1', '?q=2'],
  ['https://example.com/dir/page?x=1', '#frag'],
  ['https://example.com/dir/page?x=1', '//other.com/p'],
  ['https://example.com/dir/page?x=1', '\\\\other.com\\p'],
  ['https://example.com/dir/page?x=1', '/\\other.com/p'],
  ['https://example.com/dir/page?x=1', '\\/other.com/p'],
  ['https://example.com/dir/page?x=1', '\\root\\path'],
  ['https://example.com/dir/page?x=1', 'https:other.com/p'],
  ['https://example.com/dir/page?x=1', 'https:/other.com/p'],
  ['https://example.com/dir/page?x=1', 'http:other.com/p'],
  ['https://example.com/dir/page?x=1', 'https://0x8.0x8.0x8.0x8/p'],
  ['https://example.com/dir/page?x=1', 'https://docs.\tpython.org/3/'],
  ['https://example.com/dir/page?x=1', 'https://ישראל.com/p'],
  ['https://例え.jp/start', '/a b?q=测试'],
  ['https://example.com/', 'https://127\u30020\u30020\u30021/secret'],
  ['https://example.com/', 'ftp://other.com/file'],
];

// 8. Intentional stricter security rejections (must ALWAYS be rejected by zoder)
const mustReject = [
  'https://user@example.com/',
  'https://user:pass@example.com/',
  'https://@example.com/',
  'https://:@example.com/',
  `https://${'a'.repeat(256)}.com/`,
];

// ---- comparison --------------------------------------------------------------

const probe = new Probe(process.argv[2]);
let failed = 0;
let checked = 0;
let slowest = 0;

for (const input of parseCases) {
  checked++;
  const got = await probe.ask({ url_op: 'parse', url: input });
  slowest = Math.max(slowest, got.ms);

  let want: URL | null = null;
  try {
    want = new URL(input);
  } catch {
    want = null;
  }

  if (want === null) {
    if (got.kind !== 'invalid') {
      failed++;
      console.log(`FAIL parse ${JSON.stringify(input)}\n  want: invalid\n  got:  ${JSON.stringify(got)}`);
    }
    continue;
  }

  const proto = want.protocol.slice(0, -1);
  if (proto !== 'http' && proto !== 'https') {
    if (got.kind !== 'unsupported_scheme' || got.scheme !== proto) {
      failed++;
      console.log(`FAIL scheme ${JSON.stringify(input)}\n  want: unsupported_scheme(${proto})\n  got:  ${JSON.stringify(got)}`);
    }
    continue;
  }

  if (got.kind !== 'ok') {
    failed++;
    console.log(`FAIL parse ${JSON.stringify(input)}\n  want: ${want.href}\n  got:  ${JSON.stringify(got)}`);
    continue;
  }

  const wantDefaultPort = proto === 'https' ? 443 : 80;
  const wantPort = want.port === '' ? wantDefaultPort : Number(want.port);
  const wantPath = normalizePercentHex(want.pathname);
  const wantHref = normalizePercentHex(stripFragment(want.href));
  const gotHref = normalizePercentHex(got.href);

  if (
    got.scheme !== proto ||
    got.host !== want.hostname ||
    got.port !== wantPort ||
    got.path !== wantPath ||
    gotHref !== wantHref
  ) {
    failed++;
    console.log(
      `FAIL mismatch ${JSON.stringify(input)}\n` +
        `  want: scheme=${proto} host=${JSON.stringify(want.hostname)} port=${wantPort} path=${JSON.stringify(wantPath)} href=${JSON.stringify(wantHref)}\n` +
        `  got:  scheme=${got.scheme} host=${JSON.stringify(got.host)} port=${got.port} path=${JSON.stringify(got.path)} href=${JSON.stringify(gotHref)}`,
    );
  }
}

for (const [base, location] of resolveCases) {
  checked++;
  const got = await probe.ask({ url_op: 'resolve', base, location });
  slowest = Math.max(slowest, got.ms);

  let wantHref: string | null = null;
  try {
    const u = new URL(location, base);
    if (u.protocol === 'http:' || u.protocol === 'https:') {
      wantHref = normalizePercentHex(stripFragment(u.href));
    }
  } catch {
    wantHref = null;
  }

  if (wantHref === null) {
    if (got.ok) {
      failed++;
      console.log(`FAIL resolve(${JSON.stringify(base)}, ${JSON.stringify(location)})\n  want: invalid\n  got:  ${JSON.stringify(got)}`);
    }
  } else if (!got.ok || normalizePercentHex(got.href) !== wantHref) {
    failed++;
    console.log(
      `FAIL resolve(${JSON.stringify(base)}, ${JSON.stringify(location)})\n` +
        `  want: ${JSON.stringify(wantHref)}\n` +
        `  got:  ${JSON.stringify(got)}`,
    );
  }
}

for (const input of mustReject) {
  checked++;
  const got = await probe.ask({ url_op: 'parse', url: input });
  slowest = Math.max(slowest, got.ms);
  if (got.kind !== 'invalid') {
    failed++;
    console.log(`FAIL mustReject ${JSON.stringify(input)}\n  want: invalid\n  got:  ${JSON.stringify(got)}`);
  }
}

probe.close();
console.log(`${checked - failed}/${checked} URL cases agree with WHATWG new URL; slowest ${slowest} ms`);
process.exit(failed === 0 ? 0 : 1);

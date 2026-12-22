# Third-party notices

## oi

`qodercli-zig` contains code from oi (https://github.com/egoist/oi), commit
`dafb92a`.

| File here | oi file | Change |
|---|---|---|
| `src/base/json.zig` | `src/json.zig` | The last of several equal object keys wins |
| `src/base/util.zig` | `src/util.zig` | None |
| `src/base/platform.zig` | `src/platform.zig` | `OI_SHELL` renamed to `QODERCLI_ZIG_SHELL` |
| `src/base/regex.zig` | `src/regex.zig` | None |
| `src/base/glob.zig` | `src/glob.zig` | None |
| `src/base/diff.zig` | `src/diff.zig` | None |
| `src/base/frontmatter.zig` | `src/frontmatter.zig` | None |
| `src/model/sse.zig` | `src/sse.zig` | Size limits; the handler can stop the stream |
| `src/model/transport.zig` | `src/transport.zig` | Proxy, CA and `NO_PROXY` code kept; requests rewritten |

MIT License

Copyright (c) 2026 egoist

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

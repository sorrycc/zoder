//! Unit tests for `src/workflow/parser.zig`, ported from qodercli's
//! `workflows/workflow-parser.test.ts` plus literal/syntax edge cases.

const std = @import("std");
const json = @import("../base/json.zig");
const parser = @import("parser.zig");
const types = @import("types.zig");

test "workflow parser: parses pure literal meta and strips export statement" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const script =
        \\
        \\export const meta = {
        \\  name: 'audit',
        \\  description: 'Audit the repository',
        \\  title: 'Repo Audit',
        \\  whenToUse: `when broad review is needed`,
        \\  phases: [{ title: 'Read', detail: 'Inspect files', model: 'default' }],
        \\  inputSchema: {
        \\    type: 'object',
        \\    properties: {
        \\      scope: { type: 'string', description: 'Directory to audit' },
        \\    },
        \\    required: ['scope'],
        \\  },
        \\};
        \\
        \\phase('Read');
        \\return args;
        \\
    ;

    const res = try parser.parseWorkflowScript(std.testing.allocator, arena, script, .{ .io = std.testing.io });
    switch (res) {
        .err => |msg| {
            std.debug.print("unexpected parse error: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
        .ok => |parsed| {
            try std.testing.expectEqualStrings("audit", parsed.meta.name);
            try std.testing.expectEqualStrings("Audit the repository", parsed.meta.description);
            try std.testing.expectEqualStrings("Repo Audit", parsed.meta.title.?);
            try std.testing.expectEqualStrings("when broad review is needed", parsed.meta.when_to_use.?);
            try std.testing.expectEqual(@as(usize, 1), parsed.meta.phases.len);
            try std.testing.expectEqualStrings("Read", parsed.meta.phases[0].title);
            try std.testing.expectEqualStrings("Inspect files", parsed.meta.phases[0].detail.?);
            try std.testing.expectEqualStrings("default", parsed.meta.phases[0].model.?);
            try std.testing.expect(parsed.meta.input_schema != null);
            try std.testing.expectEqualStrings("object", json.str(parsed.meta.input_schema.?, "type"));
            try std.testing.expect(std.mem.find(u8, parsed.script_body, "phase('Read')") != null);
            try std.testing.expect(std.mem.find(u8, parsed.script_body, "export const meta") == null);
        },
    }
}

test "workflow parser: requires meta to be the first statement" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "const before = true;\nexport const meta = { name: 'x', description: 'y' };",
        "export const meta = { name: 'x', description: 'y' }, extra = 1;",
        "export const meta = 42;",
    }) |src| {
        const res = try parser.parseWorkflowScript(std.testing.allocator, arena, src, .{ .io = std.testing.io });
        try std.testing.expect(res == .err);
        try std.testing.expect(std.mem.find(u8, res.err, "FIRST statement") != null);
    }
}

test "workflow parser: rejects non-literal meta values and disallowed constructs" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct { src: []const u8, expect: []const u8 };
    const cases = [_]Case{
        .{ .src = "const name = 'x';\nexport const meta = { name, description: 'y' };", .expect = "FIRST statement" },
        .{ .src = "export const meta = { name, description: 'y' };", .expect = "non-literal" },
        .{ .src = "export const meta = { name: 'x', description: computeDescription() };", .expect = "non-literal" },
        .{ .src = "export const meta = { name: 'x' + 'y', description: 'y' };", .expect = "non-literal" },
        .{ .src = "export const meta = { name: `hi ${who}`, description: 'y' };", .expect = "template interpolation" },
        .{ .src = "export const meta = { name: 'x', description: 'y', phases: [1, , 2] };", .expect = "sparse arrays" },
        .{ .src = "export const meta = { name: 'x', description: 'y', phases: [...other] };", .expect = "spread not allowed" },
        .{ .src = "export const meta = { name: 'x', description: 'y', ...other };", .expect = "only plain properties" },
        .{ .src = "export const meta = { name: 'x', description: 'y', ['k']: 1 };", .expect = "computed keys" },
        .{ .src = "export const meta = { name: 'x', description: 'y', foo() {} };", .expect = "methods/accessors" },
        .{ .src = "export const meta = { name: 'x', description: 'y', get foo() { return 1; } };", .expect = "methods/accessors" },
        .{ .src = "export const meta = { name: 'x', description: 'y', n: +1 };", .expect = "only negative-number unary" },
        .{ .src = "export const meta = { name: 'x', description: 'y', n: !true };", .expect = "only negative-number unary" },
        .{ .src = "export const meta = { name: 'x', description: 'y', pat: /foo\\}bar/g };", .expect = "non-literal" },
    };

    for (cases) |tc| {
        const res = try parser.parseWorkflowScript(std.testing.allocator, arena, tc.src, .{ .io = std.testing.io });
        try std.testing.expect(res == .err);
        if (std.mem.find(u8, res.err, tc.expect) == null) {
            std.debug.print("for {s}\nexpected substring '{s}', got '{s}'\n", .{ tc.src, tc.expect, res.err });
            return error.TestExpectedEqual;
        }
    }
}

test "workflow parser: handles strings, templates, comments, and regexes around meta" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const script =
        \\// leading line comment with }
        \\/* leading block comment with export const meta = {} */
        \\export const meta = {
        \\  // comment inside meta with }
        \\  name: "brace-}-\"quoted\"-\u0041",
        \\  description: `template with } and 'quotes' and
        \\line break`,
        \\  /* block comment } */
        \\  inputSchema: { type: 'object', minimum: -10, max: 1_000, hex: 0x10 },
        \\}
        \\const re = /foo}bar\/baz/;
        \\return re.test("foo}bar/baz");
    ;

    const res = try parser.parseWorkflowScript(std.testing.allocator, arena, script, .{ .io = std.testing.io });
    switch (res) {
        .err => |msg| {
            std.debug.print("unexpected error: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
        .ok => |parsed| {
            try std.testing.expectEqualStrings("brace-}-\"quoted\"-A", parsed.meta.name);
            try std.testing.expectEqualStrings("template with } and 'quotes' and\nline break", parsed.meta.description);
            try std.testing.expectEqual(@as(i64, -10), json.int(parsed.meta.input_schema.?, "minimum"));
            try std.testing.expectEqual(@as(i64, 1000), json.int(parsed.meta.input_schema.?, "max"));
            try std.testing.expectEqual(@as(i64, 16), json.int(parsed.meta.input_schema.?, "hex"));
            try std.testing.expect(std.mem.startsWith(u8, parsed.script_body, "const re = /foo}bar\\/baz/;"));
        },
    }
}

test "workflow parser: rejects reserved keys and invalid inputSchema" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "constructor", "__proto__", "prototype" }) |key| {
        const src = try std.fmt.allocPrint(arena, "export const meta = {{ name: 'x', description: 'y', {s}: 'bad' }};", .{key});
        const res = try parser.parseWorkflowScript(std.testing.allocator, arena, src, .{ .io = std.testing.io });
        try std.testing.expect(res == .err);
        try std.testing.expect(std.mem.find(u8, res.err, "reserved key") != null);
    }

    const bad_schema =
        \\export const meta = {
        \\  name: 'x',
        \\  description: 'y',
        \\  inputSchema: ['not', 'a', 'schema']
        \\};
    ;
    const res1 = try parser.parseWorkflowScript(std.testing.allocator, arena, bad_schema, .{ .io = std.testing.io });
    try std.testing.expect(res1 == .err);
    try std.testing.expect(std.mem.find(u8, res1.err, "meta.inputSchema must be an object literal") != null);

    // Custom schema validator callback is invoked and formatted.
    const validator = struct {
        fn check(_: ?*anyopaque, _: std.mem.Allocator, _: json.Value) std.mem.Allocator.Error!?[]const u8 {
            return "unknown keyword 'bogus'";
        }
    }.check;
    const with_schema = "export const meta = { name: 'x', description: 'y', inputSchema: { type: 'object' } };";
    const res2 = try parser.parseWorkflowScript(std.testing.allocator, arena, with_schema, .{
        .io = std.testing.io,
        .validate_schema = .{ .func = validator },
    });
    try std.testing.expect(res2 == .err);
    try std.testing.expectEqualStrings("meta.inputSchema is invalid: unknown keyword 'bogus'", res2.err);

    // Default schema validator rejects malformed inputSchema and accepts valid non-object type schemas (matching QC).
    const invalid_meta_schema = "export const meta = { name: 'x', description: 'y', inputSchema: { type: 'bogus' } };";
    const res3 = try parser.parseWorkflowScript(std.testing.allocator, arena, invalid_meta_schema, .{ .io = std.testing.io });
    try std.testing.expect(res3 == .err);
    try std.testing.expect(std.mem.find(u8, res3.err, "meta.inputSchema is invalid:") != null);

    const num_input_schema = "export const meta = { name: 'x', description: 'y', inputSchema: { type: 'number' } };";
    const res4 = try parser.parseWorkflowScript(std.testing.allocator, arena, num_input_schema, .{ .io = std.testing.io });
    try std.testing.expect(res4 == .ok);
}

test "workflow parser: reports TypeScript syntax and includes line excerpt" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ts_script =
        \\export const meta = { name: 'x', description: 'y' };
        \\const value: string = 'nope';
    ;
    const res_short = try parser.parseWorkflowScript(std.testing.allocator, arena, ts_script, .{ .io = std.testing.io });
    try std.testing.expect(res_short == .err);
    try std.testing.expect(std.mem.find(u8, res_short.err, "plain JavaScript") != null);

    // Source context diagnostics for all three QC syntaxError fixtures.
    const f1 = "export const meta = { name: \"audit\", description: \"Audit\" }; const x: number = 1;";
    const r1 = try parser.parseWorkflowScript(std.testing.allocator, arena, f1, .{ .include_source_context = true, .io = std.testing.io });
    try std.testing.expect(r1 == .err);
    try std.testing.expect(std.mem.find(u8, r1.err, "(1:") != null);
    try std.testing.expect(std.mem.find(u8, r1.err, "const x: number = 1;") != null);
    try std.testing.expect(std.mem.find(u8, r1.err, "^") != null);
    try std.testing.expect(std.mem.find(u8, r1.err, "Workflow scripts must be plain JavaScript") != null);

    const f2 = "export const meta = { name: \"audit\", description: \"Audit\" };\nconst broken = \"unterminated;";
    const r2 = try parser.parseWorkflowScript(std.testing.allocator, arena, f2, .{ .include_source_context = true, .io = std.testing.io });
    try std.testing.expect(r2 == .err);
    try std.testing.expect(std.mem.find(u8, r2.err, "(2:") != null);
    try std.testing.expect(std.mem.find(u8, r2.err, "const broken = \"unterminated;") != null);
    try std.testing.expect(std.mem.find(u8, r2.err, "^") != null);

    const f3 = "export const meta = { name: \"audit\", description: \"Audit\" };\nconst long = \"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"; const y: number = 1;";
    const r3 = try parser.parseWorkflowScript(std.testing.allocator, arena, f3, .{ .include_source_context = true, .io = std.testing.io });
    try std.testing.expect(r3 == .err);
    try std.testing.expect(std.mem.find(u8, r3.err, "(2:") != null);
    try std.testing.expect(std.mem.find(u8, r3.err, "const y: number = 1;") != null);
    // Excerpt line must be at most 80 bytes.
    var lines = std.mem.splitScalar(u8, r3.err, '\n');
    _ = lines.next(); // header
    _ = lines.next(); // blank
    const excerpt_line = lines.next().?;
    try std.testing.expect(excerpt_line.len <= 80);
}

test "workflow parser: rejects oversized scripts and with statements" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const big = try arena.alloc(u8, types.max_script_bytes + 1);
    @memset(big, 'a');
    const res_big = try parser.parseWorkflowScript(std.testing.allocator, arena, big, .{ .io = std.testing.io });
    try std.testing.expect(res_big == .err);
    try std.testing.expect(std.mem.find(u8, res_big.err, "524288 bytes") != null);

    const with_src = "export const meta = { name: 'x', description: 'y' };\nwith ({}) { return 1; }";
    const res_with = try parser.parseWorkflowScript(std.testing.allocator, arena, with_src, .{ .io = std.testing.io });
    try std.testing.expect(res_with == .err);
    try std.testing.expect(std.mem.find(u8, res_with.err, "Script parse error") != null);

    // Trailing expression or missing semicolon on the same line after meta must fail.
    const trailing_expr = "export const meta = { name: 'x', description: 'y' } + 1;";
    const res_expr = try parser.parseWorkflowScript(std.testing.allocator, arena, trailing_expr, .{ .io = std.testing.io });
    try std.testing.expect(res_expr == .err);
    try std.testing.expect(std.mem.find(u8, res_expr.err, "non-literal") != null);

    const same_line_stmt = "export const meta = { name: 'x', description: 'y' } const x = 1;";
    const res_semi = try parser.parseWorkflowScript(std.testing.allocator, arena, same_line_stmt, .{ .io = std.testing.io });
    try std.testing.expect(res_semi == .err);
    try std.testing.expect(std.mem.find(u8, res_semi.err, "Script parse error") != null);
}

test "workflow parser: parses and compiles QC deep-research script" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const deep_research =
        \\export const meta = {
        \\  name: "deep-research",
        \\  description: "Deep research harness — fan-out web searches, fetch sources, adversarially verify claims, synthesize a cited report.",
        \\  whenToUse: "When the user wants a deep, multi-source, fact-checked research report on any topic.",
        \\  phases: [
        \\    { title: "Scope", detail: "Decompose question (from args) into 5 search angles" },
        \\    { title: "Search", detail: "5 parallel WebSearch agents, one per angle" },
        \\    { title: "Fetch", detail: "URL-dedup, fetch top 15 sources, extract falsifiable claims" },
        \\    { title: "Verify", detail: "3-vote adversarial verification per claim (need 2/3 refutes to kill)" },
        \\    { title: "Synthesize", detail: "Merge semantic dupes, rank by confidence, cite sources" }
        \\  ]
        \\};
        \\
        \\const QUESTION = typeof args === "string" ? args.trim() : "";
        \\if (!QUESTION) {
        \\  return { error: "No research question provided." };
        \\}
        \\const URL_HOST_PATTERN = /^[a-z][a-z0-9+.-]*:\/\/(?:[^/?#\\]*@)?(?:www\.)?([^/:?#@\\]+)(?::\d+)?([^?#]*)/i;
        \\const LABEL_STRIP = /[\x00-\x1f\x7f-\x9f\u200b-\u200f\u202a-\u202e\u2066-\u2069\ufeff\u0022\u201c-\u201f\u2033\u2036\u275d\u275e\u301d\u301e\uff02]/g;
        \\const normalizeUrl = (url) => {
        \\  const match = String(url).match(URL_HOST_PATTERN);
        \\  return match ? (match[1] + match[2].replace(/\/$/, "")).toLowerCase() : String(url).toLowerCase();
        \\};
        \\phase("Scope");
        \\const scope = await agent("Decompose: " + QUESTION, { label: "scope", phase: "Scope", schema: { type: "object", required: ["angles"], properties: { angles: { type: "array" } } } });
        \\if (!scope) return { error: "Scope failed" };
        \\const results = await pipeline(
        \\  scope.angles,
        \\  (angle) => agent("Search: " + angle.query, { label: "search:" + angle.label, phase: "Search" }),
        \\  (r) => parallel([() => agent("Fetch: " + normalizeUrl(r), { phase: "Fetch" })])
        \\);
        \\phase("Synthesize");
        \\return { question: QUESTION, results: results.flat().filter(Boolean) };
    ;

    const res = try parser.parseWorkflowScript(std.testing.allocator, arena, deep_research, .{ .io = std.testing.io });
    switch (res) {
        .err => |msg| {
            std.debug.print("deep-research parse failed: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
        .ok => |parsed| {
            try std.testing.expectEqualStrings("deep-research", parsed.meta.name);
            try std.testing.expectEqual(@as(usize, 5), parsed.meta.phases.len);
            try std.testing.expectEqualStrings("Synthesize", parsed.meta.phases[4].title);
        },
    }
}

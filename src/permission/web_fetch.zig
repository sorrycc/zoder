//! Permission rules and preapproved documentation hosts for WebFetch.
//! Follows QC `tools/tool-checkers/checkers/web-fetch-checker.ts`,
//! `content-checkers.ts`, and `web-fetch-preapproved.ts`, plus the
//! `WebFetch(domain:<host>)` rule syntax.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const Snapshot = @import("Snapshot.zig");
const rules = @import("rules.zig");
const web_url = @import("../base/web_url.zig");
const Allocator = std.mem.Allocator;

const preapproved_hosts = [_][]const u8{
    // Qwen ecosystem
    "qwenlm.github.io",
    "qwen.readthedocs.io",
    "modelcontextprotocol.io",

    // Top programming languages
    "docs.python.org",
    "en.cppreference.com",
    "docs.oracle.com",
    "learn.microsoft.com",
    "developer.mozilla.org",
    "go.dev",
    "pkg.go.dev",
    "www.php.net",
    "docs.swift.org",
    "kotlinlang.org",
    "ruby-doc.org",
    "doc.rust-lang.org",
    "www.typescriptlang.org",

    // Web & JavaScript frameworks/libraries
    "react.dev",
    "angular.io",
    "vuejs.org",
    "nextjs.org",
    "expressjs.com",
    "nodejs.org",
    "bun.sh",
    "jquery.com",
    "getbootstrap.com",
    "tailwindcss.com",
    "d3js.org",
    "threejs.org",
    "redux.js.org",
    "webpack.js.org",
    "jestjs.io",
    "reactrouter.com",

    // Python frameworks & libraries
    "docs.djangoproject.com",
    "flask.palletsprojects.com",
    "fastapi.tiangolo.com",
    "pandas.pydata.org",
    "numpy.org",
    "www.tensorflow.org",
    "pytorch.org",
    "scikit-learn.org",
    "matplotlib.org",
    "requests.readthedocs.io",
    "jupyter.org",

    // PHP frameworks
    "laravel.com",
    "symfony.com",
    "wordpress.org",

    // Java frameworks & libraries
    "docs.spring.io",
    "hibernate.org",
    "tomcat.apache.org",
    "gradle.org",
    "maven.apache.org",

    // .NET & C# frameworks
    "asp.net",
    "dotnet.microsoft.com",
    "nuget.org",
    "blazor.net",

    // Mobile development
    "reactnative.dev",
    "docs.flutter.dev",
    "developer.apple.com",
    "developer.android.com",

    // Data science & machine learning
    "keras.io",
    "spark.apache.org",
    "huggingface.co",
    "www.kaggle.com",

    // Databases
    "www.mongodb.com",
    "redis.io",
    "www.postgresql.org",
    "dev.mysql.com",
    "www.sqlite.org",
    "graphql.org",
    "prisma.io",

    // Cloud & DevOps
    "docs.aws.amazon.com",
    "cloud.google.com",
    "kubernetes.io",
    "www.docker.com",
    "www.terraform.io",
    "www.ansible.com",
    "docs.netlify.com",
    "devcenter.heroku.com",

    // Testing & monitoring
    "cypress.io",
    "selenium.dev",

    // Game development
    "docs.unity.com",
    "docs.unrealengine.com",

    // Other essential tools
    "git-scm.com",
    "nginx.org",
    "httpd.apache.org",
};

const PathPrefix = struct { host: []const u8, path: []const u8 };

const preapproved_paths = [_]PathPrefix{
    .{ .host = "github.com", .path = "/QwenLM" },
    .{ .host = "raw.githubusercontent.com", .path = "/QwenLM" },
    .{ .host = "vercel.com", .path = "/docs" },
};

pub fn isPreapprovedHost(hostname: []const u8, pathname: []const u8) bool {
    for (preapproved_hosts) |h| {
        if (std.ascii.eqlIgnoreCase(hostname, h)) return true;
    }
    for (preapproved_paths) |entry| {
        if (!std.ascii.eqlIgnoreCase(hostname, entry.host)) continue;
        if (std.mem.eql(u8, pathname, entry.path)) return true;
        if (std.mem.startsWith(u8, pathname, entry.path) and pathname.len > entry.path.len and pathname[entry.path.len] == '/') {
            return true;
        }
    }
    return false;
}

/// Checks WebFetch content rules and preapproved hosts for `url`.
pub fn check(a: Allocator, s: *const Snapshot, url: []const u8) Allocator.Error!c.Decision {
    if (url.len == 0) {
        return .{ .deny = .{ .kind = .other, .message = "No URL was provided, so it cannot be checked.", .decision_point = "web_fetch.no_url.deny" } };
    }
    const parsed = try web_url.parse(a, url);
    if (parsed) |p| {
        const host = normalizeHost(p.host);
        if (try matchRules(a, s, host, p.path)) |d| return d;
        // Preapproved hosts match the canonical WHATWG hostname (without
        // stripping trailing dots), so `docs.python.org.` asks like QC.
        if (isPreapprovedHost(p.host, p.path)) return .{ .allow = .{} };
    }
    const suggestion_rule = if (parsed) |p|
        try std.fmt.allocPrint(a, "WebFetch({s})", .{normalizeHost(p.host)})
    else
        try a.dupe(u8, "WebFetch");
    const suggestions = try a.alloc(c.PermissionUpdate, 1);
    suggestions[0] = .{ .add_rules = .{ .rules = try a.dupe([]const u8, &.{suggestion_rule}), .behavior = .allow, .destination = .local } };
    return .{ .ask = .{
        .reason = .{ .kind = .other, .message = try std.fmt.allocPrint(a, "Fetch {s}?", .{url}), .decision_point = "web_fetch.no_rule.ask" },
        .fillable = true,
        .suggestions = suggestions,
    } };
}

/// Used during recheck after approval: only deny rules can refuse.
pub fn denied(a: Allocator, s: *const Snapshot, url: []const u8) Allocator.Error!?c.Reason {
    if (url.len == 0) return .{ .kind = .other, .message = "No URL was provided, so it cannot be checked." };
    const p = try web_url.parse(a, url) orelse return null;
    const host = normalizeHost(p.host);
    for (s.list(.deny)) |r| {
        const content = r.content orelse continue;
        if (!rules.toolMatches(r.tool, "WebFetch")) continue;
        if (try ruleContentMatches(a, content, host, p.path)) {
            return .{
                .kind = .rule,
                .message = try std.fmt.allocPrint(a, "Permission to use WebFetch has been denied by rule {s}.", .{r.text}),
                .decision_point = "web_fetch.rule.deny",
            };
        }
    }
    return null;
}

fn normalizeHost(host: []const u8) []const u8 {
    return std.mem.trimEnd(u8, host, ".");
}

fn matchRules(a: Allocator, s: *const Snapshot, host: []const u8, path: []const u8) Allocator.Error!?c.Decision {
    for ([_]c.RuleBehavior{ .deny, .ask, .allow }) |b| {
        for (s.list(b)) |r| {
            const content = r.content orelse continue;
            if (!rules.toolMatches(r.tool, "WebFetch")) continue;
            if (!try ruleContentMatches(a, content, host, path)) continue;
            return switch (b) {
                .deny => .{ .deny = .{
                    .kind = .rule,
                    .message = try std.fmt.allocPrint(a, "Permission to use WebFetch has been denied by rule {s}.", .{r.text}),
                    .decision_point = "web_fetch.rule.deny",
                } },
                .ask => .{ .ask = .{
                    .reason = .{
                        .kind = .rule,
                        .message = try std.fmt.allocPrint(a, "WebFetch requires approval by rule {s}.", .{r.text}),
                        .decision_point = "web_fetch.rule.ask",
                    },
                } },
                .allow => .{ .allow = .{ .explicit = true } },
            };
        }
    }
    return null;
}

fn normalizeRuleHost(a: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    if (raw.len == 0) return null;
    const host = try web_url.parseHost(a, raw) orelse return null;
    return normalizeHost(host);
}

/// Matches QC's `host` and `host/path` forms as well as `domain:host`.
/// Rule hosts are normalized via WHATWG host parsing (IDNA, IPv4, IPv6) so
/// rules match normalized URLs consistently.
pub fn ruleContentMatches(a: Allocator, content: []const u8, host: []const u8, path: []const u8) Allocator.Error!bool {
    if (std.ascii.startsWithIgnoreCase(content, "domain:")) {
        const dom = std.mem.trim(u8, content["domain:".len..], " \t");
        const norm_dom = try normalizeRuleHost(a, dom) orelse return false;
        return norm_dom.len > 0 and std.ascii.eqlIgnoreCase(norm_dom, host);
    }
    if (std.mem.findScalar(u8, content, '/')) |slash| {
        if (path.len <= 1) return false;
        const rule_host = try normalizeRuleHost(a, content[0..slash]) orelse return false;
        if (!std.ascii.eqlIgnoreCase(rule_host, host)) return false;
        const norm_rule_path = try web_url.normalizePath(a, content[slash..]);
        return std.mem.eql(u8, norm_rule_path, path);
    }
    const rule_host = try normalizeRuleHost(a, content) orelse return false;
    return std.ascii.eqlIgnoreCase(rule_host, host);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "permission web_fetch: preapproved hosts and path boundaries" {
    try testing.expect(isPreapprovedHost("docs.python.org", "/3/library/"));
    try testing.expect(isPreapprovedHost("DOCS.PYTHON.ORG", "/"));
    try testing.expect(isPreapprovedHost("github.com", "/QwenLM"));
    try testing.expect(isPreapprovedHost("github.com", "/QwenLM/qwen-code"));
    try testing.expect(isPreapprovedHost("raw.githubusercontent.com", "/QwenLM/repo/main/README.md"));
    try testing.expect(isPreapprovedHost("vercel.com", "/docs"));
    try testing.expect(isPreapprovedHost("vercel.com", "/docs/cli"));

    try testing.expect(!isPreapprovedHost("example.com", "/"));
    try testing.expect(!isPreapprovedHost("github.com", "/OtherOwner/repo"));
    try testing.expect(!isPreapprovedHost("github.com", "/QwenLM-evil/repo"));
    try testing.expect(!isPreapprovedHost("vercel.com", "/other"));
    try testing.expect(!isPreapprovedHost("vercel.com", "/docs-fake"));
}

test "permission web_fetch: rule matching (domain:, host, host+path)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(try ruleContentMatches(a, "domain:example.com", "example.com", "/a"));
    try testing.expect(try ruleContentMatches(a, "DOMAIN:Example.COM", "example.com", "/"));
    try testing.expect(!try ruleContentMatches(a, "domain:example.com", "evil-example.com", "/"));
    try testing.expect(!try ruleContentMatches(a, "domain:example.com", "sub.example.com", "/"));
    try testing.expect(try ruleContentMatches(a, "example.com", "example.com", "/a"));
    try testing.expect(try ruleContentMatches(a, "example.com/docs", "example.com", "/docs"));
    try testing.expect(!try ruleContentMatches(a, "example.com/docs", "example.com", "/other"));
    // Unicode rules match normalized punycode hosts and percent-encoded paths (regardless of hex case).
    try testing.expect(try ruleContentMatches(a, "例え.jp", "xn--r8jz45g.jp", "/a"));
    try testing.expect(try ruleContentMatches(a, "domain:MÜLLER.de", "xn--mller-kva.de", "/"));
    try testing.expect(try ruleContentMatches(a, "例え.jp/路径", "xn--r8jz45g.jp", "/%E8%B7%AF%E5%BE%84"));
    try testing.expect(try ruleContentMatches(a, "docs.python.org/3/a b", "docs.python.org", "/3/a%20b"));
    // Lowercase percent-encoded URL still matches Unicode path deny rule.
    {
        const s_path = try Snapshot.create(testing.allocator, .{ .home = "/h", .data_root = "/d", .config_dir_name = ".qoder" });
        defer s_path.release();
        s_path.deny = try s_path.arena.allocator().dupe(rules.Rule, &.{
            try rules.parse(s_path.arena.allocator(), "WebFetch(例え.jp/路径)"),
        });
        try testing.expect((try check(a, s_path, "https://例え.jp/%e8%b7%af%e5%be%84")) == .deny);
        try testing.expect((try check(a, s_path, "https://xn--r8jz45g.jp/%e8%b7%af%e5%be%84")) == .deny);
    }
    // Cyrillic homograph does not match ASCII domain rule.
    try testing.expect(!try ruleContentMatches(a, "example.com", "xn--xample-2of.com", "/"));
}

test "permission web_fetch: precedence and suggestions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const s = try Snapshot.create(testing.allocator, .{ .home = "/h", .data_root = "/d", .config_dir_name = ".qoder" });
    defer s.release();

    // Unknown host asks by default and suggests WebFetch(example.com).
    const ask_d = try check(a, s, "https://example.com/page");
    try testing.expect(ask_d == .ask and ask_d.ask.fillable);
    try testing.expectEqualStrings("WebFetch(example.com)", ask_d.ask.suggestions[0].add_rules.rules[0]);

    // Preapproved host is allowed without rules.
    const pre_d = try check(a, s, "https://nodejs.org/api/fs.html");
    try testing.expect(pre_d == .allow);

    // Deny rule overrides preapproved host.
    s.deny = try s.arena.allocator().dupe(rules.Rule, &.{
        try rules.parse(s.arena.allocator(), "WebFetch(domain:nodejs.org)"),
    });
    try testing.expect((try check(a, s, "https://nodejs.org/api/fs.html")) == .deny);
    try testing.expect((try denied(a, s, "https://nodejs.org/api/fs.html")) != null);

    // Allow rule with domain: prefix allows custom host.
    s.allow = try s.arena.allocator().dupe(rules.Rule, &.{
        try rules.parse(s.arena.allocator(), "WebFetch(domain:example.com)"),
    });
    const allow_d = try check(a, s, "https://example.com/page");
    try testing.expect(allow_d == .allow and allow_d.allow.explicit);

    // Path traversal cannot bypass preapproved path prefixes or deny rules.
    try testing.expect((try check(a, s, "https://github.com/QwenLM/../OtherOwner/repo")) == .ask);
    try testing.expect((try check(a, s, "https://github.com/QwenLM/%2e%2e/OtherOwner/repo")) == .ask);
    try testing.expect((try check(a, s, "https://nodejs.org./api/fs.html")) == .deny);
    s.deny = try s.arena.allocator().dupe(rules.Rule, &.{
        try rules.parse(s.arena.allocator(), "WebFetch(nodejs.org/api/fs.html)"),
    });
    try testing.expect((try check(a, s, "https://nodejs.org/api/./fs.html")) == .deny);
    try testing.expect((try check(a, s, "https://nodejs.org/api/x/../fs.html")) == .deny);

    // Normalized URLs (spaces, non-ASCII path/query, fullwidth/ideographic look-alikes, punycode)
    // run against the same deny/allow/preapproved rules without weakening them.
    s.deny = try s.arena.allocator().dupe(rules.Rule, &.{
        try rules.parse(s.arena.allocator(), "WebFetch(docs.python.org)"),
        try rules.parse(s.arena.allocator(), "WebFetch(xn--r8jz45g.jp)"),
        try rules.parse(s.arena.allocator(), "WebFetch(müller.de)"),
    });
    try testing.expect((try check(a, s, "https://docs.python.org/3/library/foo bar")) == .deny);
    try testing.expect((try check(a, s, "https://\u{FF24}\u{FF2F}\u{FF23}\u{FF33}.python.org/3/")) == .deny);
    try testing.expect((try check(a, s, "https://docs\u{3002}python\u{3002}org/3/")) == .deny);
    try testing.expect((try check(a, s, "https://docs.python.org\u{200B}/3/")) == .deny);
    try testing.expect((try check(a, s, "https://例え.jp/路径?q=测试")) == .deny);
    try testing.expect((try check(a, s, "https://MÜLLER.de/a b")) == .deny);
    try testing.expect((try check(a, s, "https://xn--mller-kva.de/")) == .deny);
    // Preapproved host still works with spaces and non-ASCII in path/query.
    try testing.expect((try check(a, s, "https://nodejs.org/api/fs html?q=测试")) == .allow);
    // Cyrillic look-alike of a preapproved host is NOT preapproved (asks with punycode suggestion).
    const homo = try check(a, s, "https://nod\u{0435}js.org/");
    try testing.expect(homo == .ask);
    try testing.expectEqualStrings("WebFetch(xn--nodjs-1we.org)", homo.ask.suggestions[0].add_rules.rules[0]);
}

test "permission web_fetch: canonical IP deny, RTL hosts, double-slash paths, and normalized URLs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const s = try Snapshot.create(testing.allocator, .{ .home = "/h", .data_root = "/d", .config_dir_name = ".qoder" });
    defer s.release();
    s.allow = try s.arena.allocator().dupe(rules.Rule, &.{
        try rules.parse(s.arena.allocator(), "WebFetch"),
    });
    s.deny = try s.arena.allocator().dupe(rules.Rule, &.{
        try rules.parse(s.arena.allocator(), "WebFetch(8.8.8.8)"),
        try rules.parse(s.arena.allocator(), "WebFetch([2001:0db8:0000:0000::1])"),
        try rules.parse(s.arena.allocator(), "WebFetch(ישראל.com)"),
        try rules.parse(s.arena.allocator(), "WebFetch(docs.python.org)"),
    });

    // Item 1: non-canonical IPv4 and IPv6 spellings match canonical deny rules.
    for ([_][]const u8{
        "https://8.8.8.8/",
        "https://0x8.0x8.0x8.0x8/",
        "https://8.8.2056/",
        "https://010.010.010.010/",
        "https://8.8.8.8./",
        "https://134744072/",
        "https://\u{FF18}.\u{FF18}.\u{FF18}.\u{FF18}/",
        "https://\u{FF10}\u{FF58}\u{FF18}.\u{FF18}.\u{FF18}.\u{FF18}/",
        "https://[2001:db8::1]/",
        "https://[2001:0db8:0000:0000:0000:0000:0000:0001]/",
    }) |u| {
        try testing.expect((try check(a, s, u)) == .deny);
        try testing.expect((try denied(a, s, u)) != null);
    }

    // Item 2: RTL rules match both Unicode and punycode URLs.
    try testing.expect((try check(a, s, "https://ישראל.com/")) == .deny);
    try testing.expect((try check(a, s, "https://xn--4dbrk0ce.com/")) == .deny);

    // Item 4: WHATWG normalized forms hit the same deny rules.
    for ([_][]const u8{
        "https:docs.python.org/",
        "https:\\\\docs.python.org\\a",
        "https://docs.\tpython.org/",
    }) |u| {
        try testing.expect((try check(a, s, u)) == .deny);
        try testing.expect((try denied(a, s, u)) != null);
    }

    // Item 3: double leading slash and trailing-dot domains must NOT auto-allow as preapproved.
    const clean = try Snapshot.create(testing.allocator, .{ .home = "/h", .data_root = "/d", .config_dir_name = ".qoder" });
    defer clean.release();
    try testing.expect((try check(a, clean, "https://github.com/QwenLM/x")) == .allow);
    try testing.expect((try check(a, clean, "https://github.com//QwenLM/x")) == .ask);
    try testing.expect((try check(a, clean, "https://github.com//a/../QwenLM/x")) == .ask);
    try testing.expect((try check(a, clean, "https://docs.python.org./3/")) == .ask);
    try testing.expect((try check(a, clean, "https://docs.python.org../3/")) == .ask);
    try testing.expect((try check(a, clean, "https:docs.python.org/")) == .allow);
    try testing.expect((try check(a, clean, "https:\\\\docs.python.org\\a")) == .allow);
    try testing.expect((try check(a, clean, "https://docs.\tpython.org/3/")) == .allow);
}

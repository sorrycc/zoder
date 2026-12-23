//! Permission rules and preapproved documentation hosts for WebFetch.
//! Follows QC `tools/tool-checkers/checkers/web-fetch-checker.ts`,
//! `content-checkers.ts`, and `web-fetch-preapproved.ts`, plus the
//! `WebFetch(domain:<host>)` rule syntax.

const std = @import("std");
const c = @import("../runtime/contracts.zig");
const Snapshot = @import("Snapshot.zig");
const rules = @import("rules.zig");
const url_mod = @import("../mcp/url.zig");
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
    const parsed = try url_mod.parse(a, url);
    if (parsed) |p| {
        const host = normalizeHost(p.host);
        const path = try normalizePath(a, p.path);
        if (try matchRules(a, s, host, path)) |d| return d;
        if (isPreapprovedHost(host, path)) return .{ .allow = .{} };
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
    const p = try url_mod.parse(a, url) orelse return null;
    const host = normalizeHost(p.host);
    const path = try normalizePath(a, p.path);
    for (s.list(.deny)) |r| {
        const content = r.content orelse continue;
        if (!rules.toolMatches(r.tool, "WebFetch")) continue;
        if (ruleContentMatches(content, host, path)) {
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

/// Resolves `.` and `..` segments (including `%2e` / `%2E` and backslashes) so
/// path traversal cannot bypass preapproved path prefixes or path deny rules.
fn normalizePath(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (raw.len == 0) return "/";
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitAny(u8, std.mem.trimStart(u8, raw, "/"), "/\\");
    while (it.next()) |seg| {
        const dots = dotCount(seg);
        if (dots == 2) {
            _ = parts.pop();
        } else if (dots == 0) {
            try parts.append(a, seg);
        } else if (it.peek() == null) {
            try parts.append(a, "");
        }
    }
    if (parts.items.len == 0) return "/";
    return std.fmt.allocPrint(a, "/{s}", .{try std.mem.join(a, "/", parts.items)});
}

fn dotCount(name: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < name.len) : (n += 1) {
        if (name[i] == '.') {
            i += 1;
        } else if (std.ascii.startsWithIgnoreCase(name[i..], "%2e")) {
            i += 3;
        } else return 0;
    }
    return if (n <= 2) n else 0;
}

fn matchRules(a: Allocator, s: *const Snapshot, host: []const u8, path: []const u8) Allocator.Error!?c.Decision {
    for ([_]c.RuleBehavior{ .deny, .ask, .allow }) |b| {
        for (s.list(b)) |r| {
            const content = r.content orelse continue;
            if (!rules.toolMatches(r.tool, "WebFetch")) continue;
            if (!ruleContentMatches(content, host, path)) continue;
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

/// Matches QC's `host` and `host/path` forms as well as `domain:host`.
pub fn ruleContentMatches(content: []const u8, host: []const u8, path: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(content, "domain:")) {
        const dom = std.mem.trim(u8, content["domain:".len..], " \t");
        return dom.len > 0 and std.ascii.eqlIgnoreCase(dom, host);
    }
    if (std.ascii.eqlIgnoreCase(content, host)) return true;
    if (path.len > 1) {
        if (content.len == host.len + path.len and
            std.ascii.eqlIgnoreCase(content[0..host.len], host) and
            std.mem.eql(u8, content[host.len..], path))
        {
            return true;
        }
    }
    return false;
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
    try testing.expect(ruleContentMatches("domain:example.com", "example.com", "/a"));
    try testing.expect(ruleContentMatches("DOMAIN:Example.COM", "example.com", "/"));
    try testing.expect(!ruleContentMatches("domain:example.com", "evil-example.com", "/"));
    try testing.expect(!ruleContentMatches("domain:example.com", "sub.example.com", "/"));
    try testing.expect(ruleContentMatches("example.com", "example.com", "/a"));
    try testing.expect(ruleContentMatches("example.com/docs", "example.com", "/docs"));
    try testing.expect(!ruleContentMatches("example.com/docs", "example.com", "/other"));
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
}

//! Validates `.qoder/settings.json` and `.qoder/settings.local.json` before
//! `Write` or `Edit` saves them. Follows QC `cli/config/settingsContentValidator.ts`,
//! `cli/config/settings-validation.ts`, and `core/config/settingsPathDetector.ts`.

const std = @import("std");
const json = @import("../base/json.zig");
const util = @import("../base/util.zig");
const web_url = @import("../base/web_url.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;

const schema_text = @embedFile("settings_schema.json");
const max_depth = 32;
const max_displayed_errors = 5;

/// True when `file_path` ends with `/<config_dir_name>/settings.json` or
/// `/<config_dir_name>/settings.local.json` (ASCII case-insensitive).
/// Follows QC `isSettingsPath`.
pub fn isSettingsPath(file_path: []const u8, config_dir_name: []const u8) bool {
    return isSettingsPathInRoot(file_path, config_dir_name, null);
}

/// Like `isSettingsPath`, and also matches `<user_root>/settings.json` and
/// `<user_root>/settings.local.json` when `--config-dir` / `QODER_CONFIG_DIR`
/// points to a directory whose basename is not `config_dir_name`.
pub fn isSettingsPathInRoot(file_path: []const u8, config_dir_name: []const u8, user_root: ?[]const u8) bool {
    if (file_path.len == 0) return false;
    if (config_dir_name.len > 0) {
        inline for (.{ "settings.json", "settings.local.json" }) |leaf| {
            if (endsWithSettingsSuffix(file_path, config_dir_name, leaf)) return true;
        }
    }
    if (user_root) |root| {
        const trimmed = std.mem.trimEnd(u8, root, "/");
        if (trimmed.len > 0) {
            inline for (.{ "settings.json", "settings.local.json" }) |leaf| {
                if (equalsRootLeaf(file_path, trimmed, leaf)) return true;
            }
        }
    }
    return false;
}

fn equalsRootLeaf(file_path: []const u8, root: []const u8, leaf: []const u8) bool {
    if (file_path.len != root.len + 1 + leaf.len) return false;
    if (file_path[root.len] != '/') return false;
    return std.ascii.eqlIgnoreCase(file_path[0..root.len], root) and
        std.ascii.eqlIgnoreCase(file_path[root.len + 1 ..], leaf);
}

fn endsWithSettingsSuffix(file_path: []const u8, dir_name: []const u8, leaf: []const u8) bool {
    // Match `/<dir_name>/<leaf>` at the end (or `<dir_name>/<leaf>` if relative).
    const need = dir_name.len + 1 + leaf.len;
    if (file_path.len < need) return false;
    const tail = file_path[file_path.len - need ..];
    if (tail[dir_name.len] != '/') return false;
    if (!std.ascii.eqlIgnoreCase(tail[0..dir_name.len], dir_name)) return false;
    if (!std.ascii.eqlIgnoreCase(tail[dir_name.len + 1 ..], leaf)) return false;
    return file_path.len == need or file_path[file_path.len - need - 1] == '/';
}

/// Validates a proposed write/edit to a settings file.
/// Follows QC's repair rule: returns an error only when the target is a
/// settings path, `new_content` is invalid, and either the file is new or
/// `old_content` was valid.
pub fn validateWrite(
    a: Allocator,
    pinned_path: []const u8,
    real_path: []const u8,
    config_dir_name: []const u8,
    user_root: ?[]const u8,
    new_content: []const u8,
    old_content: ?[]const u8,
) Allocator.Error!?[]const u8 {
    const target_path = if (isSettingsPathInRoot(pinned_path, config_dir_name, user_root))
        pinned_path
    else if (isSettingsPathInRoot(real_path, config_dir_name, user_root))
        real_path
    else
        return null;

    const after_err = try validateSettingsJson(a, target_path, new_content) orelse return null;
    if (old_content) |old| {
        if ((try validateSettingsJson(a, target_path, old)) != null) return null;
    }
    return after_err;
}

/// Validates `content` for `file_path`. Returns null when `file_path` is not a
/// settings file or `content` is valid; returns a formatted error otherwise.
pub fn validateContent(
    a: Allocator,
    file_path: []const u8,
    config_dir_name: []const u8,
    content: []const u8,
) Allocator.Error!?[]const u8 {
    if (!isSettingsPath(file_path, config_dir_name)) return null;
    return validateSettingsJson(a, file_path, content);
}

fn validateSettingsJson(
    a: Allocator,
    file_path: []const u8,
    content: []const u8,
) Allocator.Error!?[]const u8 {
    var parsed = json.parse(a, content) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try std.fmt.allocPrint(a, "Invalid JSON in settings file: {s}", .{@errorName(e)}),
    };
    if (parsed != .object) return "Settings file must contain a JSON object.";

    // Legacy compatibility: `"model": "name"` -> `{"name": "name"}`.
    if (parsed.object.get("model")) |mv| if (mv == .string) {
        try parsed.object.put(a, "model", try json.object(a, .{ .name = mv.string }));
    };

    const doc = json.parseBorrowedOrNull(a, schema_text) orelse return error.OutOfMemory;
    const defs = json.get(doc, "defs") orelse return null;
    const root_schema = json.get(doc, "root") orelse return null;

    var ctx: Validator = .{ .a = a, .defs = defs };
    try ctx.check(root_schema, parsed, "", 0);
    if (ctx.issues.items.len == 0) return null;
    return try formatIssues(a, file_path, ctx.issues.items);
}

const Issue = struct {
    path: []const u8,
    message: []const u8,
    expected: ?[]const u8 = null,
    received: ?[]const u8 = null,
};

const Validator = struct {
    a: Allocator,
    defs: Value,
    issues: std.ArrayList(Issue) = .empty,

    fn check(self: *Validator, schema: Value, val: Value, path: []const u8, depth: usize) Allocator.Error!void {
        if (depth > max_depth or schema != .object) return;

        if (json.get(schema, "ref")) |rv| if (rv == .string) {
            const target = json.get(self.defs, rv.string) orelse return;
            try self.check(target, val, path, depth + 1);
            if (std.mem.eql(u8, rv.string, "MCPServerConfig") and val == .object) {
                if (val.object.get("qoder_url")) |qv| {
                    if (try validateQoderUrl(self.a, qv)) |msg| {
                        try self.issues.append(self.a, .{
                            .path = try childPath(self.a, path, "qoder_url"),
                            .message = msg,
                        });
                    }
                }
            }
            return;
        };

        if (json.get(schema, "anyOf")) |av| if (av == .array) {
            for (av.array.items) |branch| {
                var sub: Validator = .{ .a = self.a, .defs = self.defs };
                try sub.check(branch, val, path, depth + 1);
                if (sub.issues.items.len == 0) return;
            }
            try self.issues.append(self.a, .{
                .path = path,
                .message = "Invalid input",
            });
            return;
        };

        if (json.get(schema, "enum")) |ev| if (ev == .array) {
            for (ev.array.items) |opt| {
                if (valueEquals(val, opt)) return;
            }
            const allowed = try formatEnumValues(self.a, ev.array.items);
            try self.issues.append(self.a, .{
                .path = path,
                .message = try std.fmt.allocPrint(self.a, "Invalid option: expected one of {s}", .{allowed}),
            });
            return;
        };

        const want = json.str(schema, "type");
        if (want.len == 0) return;

        if (std.mem.eql(u8, want, "string")) {
            if (val != .string) try self.typeError(path, "string", val);
            return;
        }
        if (std.mem.eql(u8, want, "boolean")) {
            if (val != .bool) try self.typeError(path, "boolean", val);
            return;
        }
        if (std.mem.eql(u8, want, "number") or std.mem.eql(u8, want, "integer")) {
            const num = numberValue(val) orelse {
                try self.typeError(path, want, val);
                return;
            };
            if (!std.math.isFinite(num)) {
                try self.typeError(path, want, val);
                return;
            }
            if (std.mem.eql(u8, want, "integer") and num != @trunc(num)) {
                try self.issues.append(self.a, .{
                    .path = path,
                    .message = "Invalid input: expected int, received number",
                });
                return;
            }
            if (json.get(schema, "minimum")) |b| if (numberValue(b)) |min| if (num < min) {
                try self.issues.append(self.a, .{
                    .path = path,
                    .message = try std.fmt.allocPrint(self.a, "Too small: expected number to be >={s}", .{try json.stringify(self.a, b)}),
                });
            };
            if (json.get(schema, "exclusiveMinimum")) |b| if (numberValue(b)) |min| if (num <= min) {
                try self.issues.append(self.a, .{
                    .path = path,
                    .message = try std.fmt.allocPrint(self.a, "Too small: expected number to be >{s}", .{try json.stringify(self.a, b)}),
                });
            };
            if (json.get(schema, "maximum")) |b| if (numberValue(b)) |max| if (num > max) {
                try self.issues.append(self.a, .{
                    .path = path,
                    .message = try std.fmt.allocPrint(self.a, "Too big: expected number to be <={s}", .{try json.stringify(self.a, b)}),
                });
            };
            if (json.get(schema, "exclusiveMaximum")) |b| if (numberValue(b)) |max| if (num >= max) {
                try self.issues.append(self.a, .{
                    .path = path,
                    .message = try std.fmt.allocPrint(self.a, "Too big: expected number to be <{s}", .{try json.stringify(self.a, b)}),
                });
            };
            return;
        }
        if (std.mem.eql(u8, want, "array")) {
            if (val != .array) {
                try self.typeError(path, "array", val);
                return;
            }
            if (json.get(schema, "items")) |item_schema| {
                for (val.array.items, 0..) |item, i| {
                    const ip = try std.fmt.allocPrint(self.a, "{s}[{d}]", .{ path, i });
                    try self.check(item_schema, item, ip, depth + 1);
                }
            }
            return;
        }
        if (std.mem.eql(u8, want, "object")) {
            if (val != .object) {
                try self.typeError(path, "object", val);
                return;
            }
            const props = if (json.get(schema, "properties")) |p| (if (p == .object) p else null) else null;
            if (json.get(schema, "required")) |req| if (req == .array) {
                for (req.array.items) |rk| if (rk == .string) {
                    if (val.object.get(rk.string) == null) {
                        const expected_t = if (props) |p| blk: {
                            const ps = p.object.get(rk.string) orelse break :blk "unknown";
                            const t = json.str(ps, "type");
                            break :blk if (t.len > 0) t else "unknown";
                        } else "unknown";
                        try self.issues.append(self.a, .{
                            .path = try childPath(self.a, path, rk.string),
                            .message = try std.fmt.allocPrint(self.a, "Invalid input: expected {s}, received undefined", .{expected_t}),
                            .expected = expected_t,
                            .received = "undefined",
                        });
                    }
                };
            };
            if (json.get(schema, "forbidden")) |forb| if (forb == .object) {
                for (forb.object.keys(), forb.object.values()) |fk, fm| {
                    if (val.object.get(fk) != null) {
                        try self.issues.append(self.a, .{
                            .path = try childPath(self.a, path, fk),
                            .message = if (fm == .string) fm.string else "Removed setting field.",
                        });
                    }
                }
            };
            const addl = json.get(schema, "additionalProperties");
            for (val.object.keys(), val.object.values()) |k, v| {
                if (props) |p| if (p.object.get(k)) |prop_schema| {
                    try self.check(prop_schema, v, try childPath(self.a, path, k), depth + 1);
                    continue;
                };
                if (addl) |ap| switch (ap) {
                    .bool => |allowed| if (!allowed) {
                        try self.issues.append(self.a, .{
                            .path = path,
                            .message = try std.fmt.allocPrint(self.a, "Unrecognized key: \"{s}\"", .{k}),
                        });
                    },
                    .object => try self.check(ap, v, try childPath(self.a, path, k), depth + 1),
                    else => {},
                };
            }
            return;
        }
    }

    fn typeError(self: *Validator, path: []const u8, expected: []const u8, val: Value) Allocator.Error!void {
        const received = describeType(val);
        try self.issues.append(self.a, .{
            .path = path,
            .message = try std.fmt.allocPrint(self.a, "Invalid input: expected {s}, received {s}", .{ expected, received }),
            .expected = expected,
            .received = received,
        });
    }
};

fn childPath(a: Allocator, base: []const u8, key: []const u8) Allocator.Error![]const u8 {
    if (base.len == 0) return key;
    return std.fmt.allocPrint(a, "{s}.{s}", .{ base, key });
}

fn describeType(v: Value) []const u8 {
    return switch (v) {
        .null => "null",
        .bool => "boolean",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

fn numberValue(v: Value) ?f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn valueEquals(a: Value, b: Value) bool {
    if (a == .string and b == .string) return std.mem.eql(u8, a.string, b.string);
    if (a == .bool and b == .bool) return a.bool == b.bool;
    if (a == .null and b == .null) return true;
    if (numberValue(a)) |na| if (numberValue(b)) |nb| return na == nb;
    return false;
}

fn formatEnumValues(a: Allocator, items: []const Value) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (items, 0..) |item, i| {
        if (i > 0) try out.append(a, '|');
        try out.appendSlice(a, try json.stringify(a, item));
    }
    return out.items;
}

/// Static validation for `mcpServers.<name>.qoder_url`, matching QC
/// `packages/qoder/mcp/managedUrl.ts`.
fn validateQoderUrl(a: Allocator, val: Value) Allocator.Error!?[]const u8 {
    if (val != .string) return null; // type check already reported
    const s = val.string;
    // `${VAR}` placeholders are expanded at connect time.
    if (hasEnvTemplate(s)) return null;
    if (util.trimJsSpace(s).len == 0) return "qoder_url must be a non-empty URL";
    return switch (try web_url.parseDetailedWithOptions(a, s, .{ .allow_credentials = true })) {
        .invalid => "qoder_url must be a valid URL",
        .unsupported_scheme => "qoder_url must use HTTPS and must not contain credentials or a fragment",
        .ok => |p| if (!p.secure() or p.host.len == 0 or p.has_credentials or p.has_fragment)
            "qoder_url must use HTTPS and must not contain credentials or a fragment"
        else
            null,
    };
}

fn hasEnvTemplate(s: []const u8) bool {
    var i: usize = 0;
    while (std.mem.findPos(u8, s, i, "${")) |open| {
        const close = std.mem.findScalarPos(u8, s, open + 2, '}') orelse return false;
        if (close > open + 2) return true;
        i = open + 2;
    }
    return false;
}

fn formatIssues(a: Allocator, file_path: []const u8, issues: []const Issue) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Invalid configuration in {s}:\n\n", .{file_path});
    const shown = @min(issues.len, max_displayed_errors);
    for (issues[0..shown]) |iss| {
        try out.print(a, "Error in: {s}\n", .{if (iss.path.len > 0) iss.path else "(root)"});
        try out.print(a, "    {s}\n", .{iss.message});
        if (iss.expected) |exp| if (iss.received) |rec| {
            try out.print(a, "Expected: {s}, but received: {s}\n", .{ exp, rec });
        };
        try out.append(a, '\n');
    }
    if (issues.len > max_displayed_errors) {
        try out.print(a, "...and {d} more errors.\n\n", .{issues.len - max_displayed_errors});
    }
    try out.appendSlice(a, "Please fix the configuration.\nSee the settings documentation for details.");
    return out.items;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "settings_validate: path detection" {
    try testing.expect(isSettingsPath("/project/.qoder/settings.json", ".qoder"));
    try testing.expect(isSettingsPath("/project/.qoder/settings.local.json", ".qoder"));
    try testing.expect(isSettingsPath("/home/user/.QODER/Settings.JSON", ".qoder"));
    try testing.expect(isSettingsPath("/deep/nested/.qoder/SETTINGS.LOCAL.JSON", ".qoder"));
    try testing.expect(!isSettingsPath("/project/settings.json", ".qoder"));
    try testing.expect(!isSettingsPath("/project/.qoder/settings.json.bak", ".qoder"));
    try testing.expect(!isSettingsPath("/project/.qoder/my-settings.json", ".qoder"));
    try testing.expect(!isSettingsPath("/project/foo.qoder/settings.json", ".qoder"));
}

test "settings_validate: valid, invalid, legacy model, forbidden fields, qoder_url, and repair rule" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = "/ws/.qoder/settings.json";

    // Non-settings path skips validation.
    try testing.expect((try validateContent(a, "/ws/config.json", ".qoder", "{ bad")) == null);

    // Valid objects, including empty object, unknown top-level keys (passthrough), and legacy string model.
    try testing.expect((try validateContent(a, p, ".qoder", "{}")) == null);
    try testing.expect((try validateContent(a, p, ".qoder", "{\"model\":{\"name\":\"m1\"}}")) == null);
    try testing.expect((try validateContent(a, p, ".qoder", "{\"model\":\"ultimate\"}")) == null);
    try testing.expect((try validateContent(a, p, ".qoder", "{\"customUnknownKey\":123}")) == null);

    // Invalid JSON and non-object JSON.
    const bad_json = (try validateContent(a, p, ".qoder", "{ bad")).?;
    try testing.expect(std.mem.find(u8, bad_json, "Invalid JSON in settings file") != null);
    try testing.expectEqualStrings("Settings file must contain a JSON object.", (try validateContent(a, p, ".qoder", "[]")).?);
    try testing.expectEqualStrings("Settings file must contain a JSON object.", (try validateContent(a, p, ".qoder", "\"str\"")).?);

    // Invalid known field types.
    const bad_perm = (try validateContent(a, p, ".qoder", "{\"permissions\":5}")).?;
    try testing.expect(std.mem.find(u8, bad_perm, "Error in: permissions") != null);
    try testing.expect(std.mem.find(u8, bad_perm, "Expected: object, but received: number") != null);

    const bad_model = (try validateContent(a, p, ".qoder", "{\"model\":{\"name\":123}}")).?;
    try testing.expect(std.mem.find(u8, bad_model, "Error in: model.name") != null);

    // Removed provider field is rejected with QC's message.
    const bad_prov = (try validateContent(a, p, ".qoder", "{\"providers\":{\"p\":{\"image\":true}}}")).?;
    try testing.expect(std.mem.find(u8, bad_prov, "providers[provider].image has been removed") != null);

    // qoder_url validation: WHATWG URL parsing, ${VAR} templates, scheme/credentials/fragment checks.
    for ([_][]const u8{
        "https://gw.example.com/mcp",
        "https:x.com",
        "https:/x.com",
        "  https://x.com/  ",
        "https://@x.com/",
        "https://:@x.com/",
        "https://x.com/#",
        "${MY_URL}",
        "https://${HOST}/mcp",
    }) |ok_url| {
        const doc = try std.fmt.allocPrint(a, "{{\"mcpServers\":{{\"s\":{{\"qoder_url\":\"{s}\"}}}}}}", .{ok_url});
        try testing.expect((try validateContent(a, p, ".qoder", doc)) == null);
    }
    for ([_][]const u8{ "", "   ", "\u{00A0}\u{3000}" }) |empty_url| {
        const doc = try std.fmt.allocPrint(a, "{{\"mcpServers\":{{\"s\":{{\"qoder_url\":\"{s}\"}}}}}}", .{empty_url});
        const err = (try validateContent(a, p, ".qoder", doc)).?;
        try testing.expect(std.mem.find(u8, err, "qoder_url must be a non-empty URL") != null);
    }
    for ([_][]const u8{
        "https://a b/",
        "https://user:pass@a b/",
        "ftp://",
        "file://a b/c",
        "custom://user@/",
        "custom://:80/",
        "\u{00A0}https://x.com/\u{00A0}",
        "${}",
    }) |invalid_url| {
        const doc = try std.fmt.allocPrint(a, "{{\"mcpServers\":{{\"s\":{{\"qoder_url\":\"{s}\"}}}}}}", .{invalid_url});
        const err = (try validateContent(a, p, ".qoder", doc)).?;
        try testing.expect(std.mem.find(u8, err, "qoder_url must be a valid URL") != null);
    }
    for ([_][]const u8{
        "http://gw.example.com",
        "ftp://gw.example.com",
        "mailto:a@b.com",
        "https://user:pass@x.com/",
        "https://user@x.com/",
        "https://:pass@x.com/",
        "https://x.com/#frag",
    }) |policy_bad| {
        const doc = try std.fmt.allocPrint(a, "{{\"mcpServers\":{{\"s\":{{\"qoder_url\":\"{s}\"}}}}}}", .{policy_bad});
        const err = (try validateContent(a, p, ".qoder", doc)).?;
        try testing.expect(std.mem.find(u8, err, "qoder_url must use HTTPS and must not contain credentials or a fragment") != null);
    }

    // Content starting with a UTF-8 BOM is rejected as invalid JSON (matching QC JSON.parse).
    const bom_err = (try validateContent(a, p, ".qoder", "\u{FEFF}{}")).?;
    try testing.expect(std.mem.find(u8, bom_err, "Invalid JSON in settings file") != null);

    // Repair rule: new file invalid -> blocked; existing valid -> blocked; existing invalid -> allowed.
    try testing.expect((try validateWrite(a, p, p, ".qoder", null, "{\"permissions\":5}", null)) != null);
    try testing.expect((try validateWrite(a, p, p, ".qoder", null, "{\"permissions\":5}", "{}")) != null);
    try testing.expect((try validateWrite(a, p, p, ".qoder", null, "{\"permissions\":5}", "{ broken")) == null);
    // Symlink pointing to settings.json is also validated.
    try testing.expect((try validateWrite(a, "/ws/link.json", p, ".qoder", null, "{\"permissions\":5}", "{}")) != null);
    // Custom --config-dir / QODER_CONFIG_DIR root is validated even when basename != .qoder.
    try testing.expect((try validateWrite(a, "/tmp/custom-cfg/settings.json", "/tmp/custom-cfg/settings.json", ".qoder", "/tmp/custom-cfg", "{\"permissions\":5}", null)) != null);
    try testing.expect((try validateWrite(a, "/tmp/custom-cfg/other.json", "/tmp/custom-cfg/other.json", ".qoder", "/tmp/custom-cfg", "{\"permissions\":5}", null)) == null);
    // Writing BOM-prefixed content to a new or previously valid settings file is rejected;
    // an already-BOM-prefixed file on disk is treated as already invalid (repair rule allows editing it).
    try testing.expect((try validateWrite(a, p, p, ".qoder", null, "\u{FEFF}{\"model\":{\"name\":\"m1\"}}", null)) != null);
    try testing.expect((try validateWrite(a, p, p, ".qoder", null, "\u{FEFF}{\"model\":{\"name\":\"m2\"}}", "{\"model\":{\"name\":\"m1\"}}")) != null);
    try testing.expect((try validateWrite(a, p, p, ".qoder", null, "\u{FEFF}{\"model\":{\"name\":\"m2\"}}", "\u{FEFF}{\"model\":{\"name\":\"m1\"}}")) == null);
    try testing.expect((try validateWrite(a, p, p, ".qoder", null, "{\"permissions\":5}", "\u{FEFF}{\"model\":{\"name\":\"m1\"}}")) == null);
}

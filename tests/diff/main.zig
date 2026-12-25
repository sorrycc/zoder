//! Exposes the search engine and the shell parser to `rg.ts` and `shell.ts`.
//! Reads one JSON request per line and answers with one JSON line. Never part
//! of the product.

const std = @import("std");
const q = @import("qodercli");
const json = q.json;
const Allocator = std.mem.Allocator;

pub fn main(init: std.process.Init) !void {
    var in_buf: [64 * 1024]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, &in_buf);
    var out_buf: [64 * 1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    while (true) {
        var arena: std.heap.ArenaAllocator = .init(init.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var line: std.Io.Writer.Allocating = .init(a);
        _ = in.interface.streamDelimiter(&line.writer, '\n') catch |e| if (e == error.EndOfStream) break else return e;
        in.interface.toss(1);
        const request = try json.parse(a, line.written());
        const start = q.util.monoMs(init.io);
        var answer = if (json.get(request, "url_op") != null)
            try checkUrl(a, request)
        else if (json.get(request, "schema_op") != null)
            try checkSchema(a, request)
        else if (json.get(request, "command")) |c|
            try shell(a, c.string)
        else
            try grep(a, init.gpa, init.io, request);
        try json.put(a, &answer, "ms", .{ .integer = q.util.monoMs(init.io) - start });
        try json.write(&out.interface, answer, .{});
        try out.interface.writeByte('\n');
        try out.interface.flush();
    }
}

fn grep(a: Allocator, gpa: Allocator, io: std.Io, r: json.Value) !json.Value {
    const cancel: q.Cancel = .{};
    var problem: []const u8 = "";
    const found = q.grep_tool.search(a, gpa, io, .{
        .pattern = json.str(r, "pattern"),
        .root = json.str(r, "root"),
        .glob = json.str(r, "glob"),
        .type = json.str(r, "type"),
        .mode = std.meta.stringToEnum(q.grep_tool.Mode, json.str(r, "mode")).?,
        .before = @intCast(json.int(r, "before")),
        .after = @intCast(json.int(r, "after")),
        .ignore_case = json.boolean(r, "ignore_case"),
        .only_matching = json.boolean(r, "only_matching"),
        .multiline = json.boolean(r, "multiline"),
    }, .{ .config_dir_name = ".qoder", .home = json.str(r, "home"), .cancel = &cancel }, &problem) catch |e|
        return json.object(a, .{ .failed = @errorName(e), .problem = problem });
    var files = json.emptyArray(a);
    for (found.files) |f| {
        var lines = json.emptyArray(a);
        for (f.lines) |l| if (l.kind != .separator) try json.push(&lines, try json.from(a, .{ l.number, @as([]const u8, @tagName(l.kind)), l.text }));
        try json.push(&files, try json.object(a, .{ .path = f.rel, .count = f.count, .lines = lines }));
    }
    return json.object(a, .{ .files = files, .outcome = @as([]const u8, @tagName(found.outcome)) });
}

fn shell(a: Allocator, command: []const u8) !json.Value {
    const x = try q.shell_analyze.analyze(a, command);
    var commands = json.emptyArray(a);
    // Only what the text itself contains: tree-sitter does not look into the
    // arguments of `sh -c`.
    for (x.base.commands) |cmd| if (cmd.words.len > 0) {
        try json.push(&commands, .{ .string = cmd.words[0].raw });
    };
    return json.object(a, .{ .incomplete = x.base.incomplete, .commands = commands });
}

fn checkSchema(a: Allocator, r: json.Value) !json.Value {
    const op = json.str(r, "schema_op");
    const schema = json.get(r, "schema") orelse .null;
    if (std.mem.eql(u8, op, "validate_schema")) {
        const err = try q.schema.validateSchema(a, schema);
        return json.object(a, .{ .ok = err == null, .@"error" = err });
    }
    if (std.mem.eql(u8, op, "validate_strict")) {
        const val = json.get(r, "value") orelse .null;
        const err = try q.schema.validateStrict(a, schema, val);
        return json.object(a, .{ .ok = err == null, .@"error" = err });
    }
    const mode_s = json.strOr(r, "mode", "coerce");
    const mode: q.schema.Mode = if (std.mem.eql(u8, mode_s, "strict"))
        .strict
    else if (std.mem.eql(u8, mode_s, "coerce-on-failure"))
        .coerce_on_failure
    else
        .coerce;
    var val = try json.clone(a, json.get(r, "value") orelse .null);
    const err = try q.schema.validateWithMode(a, schema, &val, mode);
    return json.object(a, .{ .ok = err == null, .@"error" = err, .value = val });
}

fn checkUrl(a: Allocator, r: json.Value) !json.Value {
    const op = json.str(r, "url_op");
    if (std.mem.eql(u8, op, "resolve")) {
        const resolved = try q.web_url.resolve(a, json.str(r, "base"), json.str(r, "location"));
        return json.object(a, .{ .ok = resolved != null, .href = resolved });
    }
    return switch (try q.web_url.parseDetailed(a, json.str(r, "url"))) {
        .ok => |p| json.object(a, .{
            .kind = "ok",
            .scheme = p.scheme,
            .host = p.host,
            .port = p.port,
            .explicit_port = p.explicit_port,
            .path = p.path,
            .query = p.query,
            .href = try p.format(a),
        }),
        .unsupported_scheme => |scheme| json.object(a, .{
            .kind = "unsupported_scheme",
            .scheme = scheme,
        }),
        .invalid => json.object(a, .{ .kind = "invalid" }),
    };
}

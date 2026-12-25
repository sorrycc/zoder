//! JSON Schema validator matching QC's `packages/core/src/utils/schemaValidator.ts`
//! (Ajv Draft-07 by default, Draft-2020-12 when `$schema` is
//! `https://json-schema.org/draft/2020-12/schema`, plus `ajv-formats` full mode).
//!
//! Existing tool callers use `validate` / `validateDetailed`, which coerce simple
//! scalar values in place and report the first issue with QC's wording. Callers
//! that need non-coercing or strict validation use `validateWithMode` or
//! `validateStrict`. Schema definitions themselves are checked with
//! `validateSchema` (AJV meta-schema parity) and `validateAgentSchema` (root
//! object + `required` within `properties`).

const std = @import("std");
const json = @import("../base/json.zig");
const c = @import("../runtime/contracts.zig");
const formats = @import("schema_formats.zig");

const Allocator = std.mem.Allocator;
const Value = json.Value;

pub const draft_2020_12_uri = "https://json-schema.org/draft/2020-12/schema";
pub const draft_07_uri_hash = "http://json-schema.org/draft-07/schema#";
pub const draft_07_uri = "http://json-schema.org/draft-07/schema";

const max_depth: usize = 128;

pub const Mode = enum {
    coerce,
    coerce_on_failure,
    strict,
};

const Draft = enum {
    draft07,
    draft2020_12,
    unsupported,
};

const RefFrame = struct {
    ref: []const u8,
    value_ptr: *const Value,
};

const Context = struct {
    arena: Allocator,
    root_schema: Value,
    draft: Draft,
    coerce: bool,
    /// When true (from `validateStrict`), unresolvable `$ref` and invalid schema
    /// constructs fail immediately instead of being skipped.
    strict_schema_errors: bool,
    re_cache: formats.RegexCache = .{},
    ref_stack: std.ArrayList(RefFrame) = .empty,
    /// Set when compilation/schema-level failure occurs in lenient `validate` mode
    /// (such as an unresolvable `$ref` or invalid `pattern` regex).
    lenient_skip: bool = false,

    fn deinit(ctx: *Context) void {
        ctx.re_cache.deinit();
    }
};

// ---- public API -------------------------------------------------------------

/// Converts values of `input` in place. Returns the problem, or null.
pub fn validate(arena: Allocator, schema: Value, input: *Value) Allocator.Error!?[]const u8 {
    return validateWithMode(arena, schema, input, .coerce);
}

/// Converts values of `input` in place. Returns structured failure info, or null.
pub fn validateDetailed(arena: Allocator, schema: Value, input: *Value) Allocator.Error!?c.SchemaIssue {
    return validateDetailedWithMode(arena, schema, input, .coerce);
}

/// Validates `input` against `schema` with an explicit coercion mode (`coerce`,
/// `coerce_on_failure`, or `strict`). Matches QC `SchemaValidator.validate`.
pub fn validateWithMode(arena: Allocator, schema: Value, input: *Value, mode: Mode) Allocator.Error!?[]const u8 {
    return if (try validateDetailedWithMode(arena, schema, input, mode)) |issue| issue.message else null;
}

/// Validates `input` against `schema` with an explicit coercion mode and returns
/// structured failure details. Matches QC `SchemaValidator.validateWithDetails`.
pub fn validateDetailedWithMode(arena: Allocator, schema: Value, input: *Value, mode: Mode) Allocator.Error!?c.SchemaIssue {
    if (schema == .null) return null;
    if (input.* != .object and input.* != .array) {
        return .{ .keyword = .other, .message = "Value of params must be an object" };
    }

    const draft = detectDraft(schema);
    if (draft == .unsupported) return null;

    // Never silently ignore unsupported standard validation keywords.
    if (try findUnsupportedKeyword(arena, schema, draft, 0)) |unsupported_msg| {
        return .{ .keyword = .other, .message = unsupported_msg };
    }

    switch (mode) {
        .strict => {
            return runCheck(arena, schema, input, draft, false, false, "params");
        },
        .coerce => {
            return runCheck(arena, schema, input, draft, true, false, "params");
        },
        .coerce_on_failure => {
            // Check strictly first without mutating `input`.
            if ((try runCheck(arena, schema, input, draft, false, false, "params")) == null) {
                return null;
            }
            // Retry with coercion on a deep clone; commit only if valid.
            var cloned = try json.clone(arena, input.*);
            const issue = try runCheck(arena, schema, &cloned, draft, true, false, "params");
            if (issue == null) {
                input.* = cloned;
                return null;
            }
            return issue;
        },
    }
}

/// Strict validation matching QC `SchemaValidator.validateStrict`:
/// - never coerces or mutates `input`
/// - accepts any root JSON type (primitives, arrays, objects, null)
/// - uses `"data"` as the root error path
/// - fails on invalid schemas, unsupported `$schema`, unresolvable `$ref`, or unsupported keywords
pub fn validateStrict(arena: Allocator, schema: Value, input: Value) Allocator.Error!?[]const u8 {
    if (schema != .object and schema != .bool) {
        return "schema must be an object or boolean";
    }
    const draft = detectDraft(schema);
    if (draft == .unsupported) {
        const uri = json.str(schema, "$schema");
        return try std.fmt.allocPrint(arena, "unsupported $schema \"{s}\"", .{uri});
    }
    if (try findUnsupportedKeyword(arena, schema, draft, 0)) |unsupported_msg| {
        return unsupported_msg;
    }
    if (try validateSchemaInner(arena, schema, draft, 0)) |schema_err| {
        return schema_err;
    }
    var copy = input;
    return if (try runCheck(arena, schema, &copy, draft, false, true, "data")) |issue| issue.message else null;
}

/// Validates a JSON Schema definition itself, matching QC `SchemaValidator.validateSchema`
/// (Draft-07 or Draft-2020-12 meta-schema). Unrecognized `$schema` URIs are skipped
/// (return null) as in QC, while unsupported standard validation keywords return a clear error.
pub fn validateSchema(arena: Allocator, schema: Value) Allocator.Error!?[]const u8 {
    if (schema == .null) return null;
    if (schema != .object and schema != .bool) {
        return "data must be object,boolean";
    }
    const draft = detectDraft(schema);
    if (draft == .unsupported) return null;
    if (try findUnsupportedKeyword(arena, schema, draft, 0)) |unsupported_msg| {
        return unsupported_msg;
    }
    return validateSchemaInner(arena, schema, draft, 0);
}

/// Stricter schema check for `agent(prompt, { schema })` structured output:
/// runs `validateSchema`, rejects unrecognized `$schema` URIs, requires root
/// `{ type: "object", properties: { ... } }`, checks that `required` entries
/// are declared in `properties` (at root and nested object schemas), and flags
/// obviously unsatisfiable bounds (`minimum > maximum`, `minLength > maxLength`,
/// `minItems > maxItems`, `minProperties > maxProperties`).
pub fn validateAgentSchema(arena: Allocator, schema: Value) Allocator.Error!?[]const u8 {
    if (schema != .object) {
        return "schema must be an object with { type: \"object\", properties: { ... } } at root";
    }
    const draft = detectDraft(schema);
    if (draft == .unsupported) {
        const uri = json.str(schema, "$schema");
        return try std.fmt.allocPrint(arena, "unsupported $schema \"{s}\"", .{uri});
    }
    if (try findUnsupportedKeyword(arena, schema, draft, 0)) |unsupported_msg| {
        return unsupported_msg;
    }
    if (try validateSchemaInner(arena, schema, draft, 0)) |err| {
        return err;
    }
    const root_type = json.get(schema, "type") orelse return "schema root must declare type: \"object\"";
    if (root_type != .string or !std.mem.eql(u8, root_type.string, "object")) {
        return "schema root must declare type: \"object\"";
    }
    const root_props = json.get(schema, "properties") orelse return "schema root must declare a properties object";
    if (root_props != .object) {
        return "schema root must declare a properties object";
    }
    return checkAgentSchemaNode(arena, schema, schema, draft, null, "schema", 0);
}

/// Extracts top-level `required` property names from a JSON schema.
pub fn requiredKeys(arena: Allocator, schema: Value) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (json.arr(schema, "required")) |name| {
        if (name == .string) try out.append(arena, name.string);
    }
    return out.items;
}

// ---- draft & unsupported keyword detection ----------------------------------

fn detectDraft(schema: Value) Draft {
    if (schema != .object) return .draft07;
    const raw = json.get(schema, "$schema") orelse return .draft07;
    if (raw != .string) return .draft07;
    if (std.mem.eql(u8, raw.string, draft_2020_12_uri)) return .draft2020_12;
    if (std.mem.eql(u8, raw.string, draft_07_uri_hash) or std.mem.eql(u8, raw.string, draft_07_uri)) return .draft07;
    return .unsupported;
}

/// Standard JSON Schema / `ajv-formats` validation keywords that are deliberately
/// not implemented and must fail with a clear error rather than pass silently.
fn isUnsupportedStandardKeyword(key: []const u8) bool {
    const Unsupported = enum {
        unevaluatedProperties,
        unevaluatedItems,
        @"$dynamicRef",
        @"$dynamicAnchor",
        @"$recursiveRef",
        @"$recursiveAnchor",
        formatMinimum,
        formatMaximum,
        formatExclusiveMinimum,
        formatExclusiveMaximum,
    };
    return std.meta.stringToEnum(Unsupported, key) != null;
}

fn findUnsupportedKeyword(arena: Allocator, schema: Value, draft: Draft, depth: usize) Allocator.Error!?[]const u8 {
    if (depth > max_depth or schema != .object) return null;
    for (schema.object.keys(), schema.object.values()) |k, v| {
        if (isUnsupportedStandardKeyword(k)) {
            return try std.fmt.allocPrint(arena, "unsupported schema keyword \"{s}\"", .{k});
        }
        if (std.mem.eql(u8, k, "$ref") and v == .string) {
            if (!std.mem.startsWith(u8, v.string, "#")) {
                return try std.fmt.allocPrint(arena, "unsupported non-local $ref \"{s}\"", .{v.string});
            }
        }
    }
    // Recurse into schema-bearing containers.
    const map_keys = [_][]const u8{ "properties", "patternProperties", "$defs", "definitions", "dependentSchemas" };
    for (map_keys) |mk| {
        if (json.get(schema, mk)) |m| if (m == .object) {
            for (m.object.values()) |sub| {
                if (try findUnsupportedKeyword(arena, sub, draft, depth + 1)) |msg| return msg;
            }
        };
    }
    if (json.get(schema, "dependencies")) |deps| if (deps == .object) {
        for (deps.object.values()) |dep| {
            if (dep == .object) {
                if (try findUnsupportedKeyword(arena, dep, draft, depth + 1)) |msg| return msg;
            }
        }
    };
    const arr_keys = [_][]const u8{ "allOf", "anyOf", "oneOf", "prefixItems" };
    for (arr_keys) |ak| {
        if (std.mem.eql(u8, ak, "prefixItems") and draft != .draft2020_12) continue;
        if (json.get(schema, ak)) |arr| if (arr == .array) {
            for (arr.array.items) |sub| {
                if (try findUnsupportedKeyword(arena, sub, draft, depth + 1)) |msg| return msg;
            }
        };
    }
    const single_keys = [_][]const u8{ "additionalProperties", "additionalItems", "not", "if", "then", "else", "propertyNames", "contains" };
    for (single_keys) |sk| {
        if (json.get(schema, sk)) |sub| {
            if (try findUnsupportedKeyword(arena, sub, draft, depth + 1)) |msg| return msg;
        }
    }
    if (json.get(schema, "items")) |items_v| {
        if (items_v == .object) {
            if (try findUnsupportedKeyword(arena, items_v, draft, depth + 1)) |msg| return msg;
        } else if (items_v == .array and draft == .draft07) {
            for (items_v.array.items) |sub| {
                if (try findUnsupportedKeyword(arena, sub, draft, depth + 1)) |msg| return msg;
            }
        }
    }
    return null;
}

// ---- core validation engine -------------------------------------------------

fn runCheck(
    arena: Allocator,
    schema: Value,
    input: *Value,
    draft: Draft,
    coerce_values: bool,
    strict_schema_errors: bool,
    root_path: []const u8,
) Allocator.Error!?c.SchemaIssue {
    var ctx: Context = .{
        .arena = arena,
        .root_schema = schema,
        .draft = draft,
        .coerce = coerce_values,
        .strict_schema_errors = strict_schema_errors,
    };
    defer ctx.deinit();

    // In lenient mode, pre-check `$ref` resolvability and regex syntax so a broken
    // schema skips validation like AJV's `try { validator.compile(schema) } catch { return null }`.
    if (!strict_schema_errors) {
        if (try hasLenientCompileError(&ctx, schema, 0)) return null;
    }

    var segs: std.ArrayList(c.SchemaPathSegment) = .empty;
    const issue = try check(&ctx, schema, input, root_path, &segs, 0);
    if (ctx.lenient_skip) return null;
    return issue;
}

fn hasLenientCompileError(ctx: *Context, schema: Value, depth: usize) Allocator.Error!bool {
    if (depth > max_depth) return false;
    if (schema != .object) return false;

    if (json.get(schema, "$ref")) |ref_v| {
        if (ref_v == .string) {
            if (try resolveLocalRef(ctx.arena, ctx.root_schema, ref_v.string) == null) return true;
        }
    }
    if (json.get(schema, "pattern")) |pat_v| {
        if (pat_v == .string) {
            const runner = ctx.re_cache.get() orelse return true;
            if (!runner.isValidPattern(pat_v.string, "u")) return true;
        }
    }
    if (json.get(schema, "patternProperties")) |pp| if (pp == .object) {
        for (pp.object.keys(), pp.object.values()) |pat, sub| {
            const runner = ctx.re_cache.get() orelse return true;
            if (!runner.isValidPattern(pat, "u")) return true;
            if (try hasLenientCompileError(ctx, sub, depth + 1)) return true;
        }
    };

    const map_keys = [_][]const u8{ "properties", "dependentSchemas" };
    for (map_keys) |mk| {
        if (json.get(schema, mk)) |m| if (m == .object) {
            for (m.object.values()) |sub| {
                if (try hasLenientCompileError(ctx, sub, depth + 1)) return true;
            }
        };
    }
    if (json.get(schema, "dependencies")) |deps| if (deps == .object) {
        for (deps.object.values()) |dep| {
            if (dep == .object and try hasLenientCompileError(ctx, dep, depth + 1)) return true;
        }
    };
    const arr_keys = [_][]const u8{ "allOf", "anyOf", "oneOf", "prefixItems" };
    for (arr_keys) |ak| {
        if (std.mem.eql(u8, ak, "prefixItems") and ctx.draft != .draft2020_12) continue;
        if (json.get(schema, ak)) |arr| if (arr == .array) {
            for (arr.array.items) |sub| {
                if (try hasLenientCompileError(ctx, sub, depth + 1)) return true;
            }
        };
    }
    const single_keys = [_][]const u8{ "additionalProperties", "additionalItems", "not", "if", "then", "else", "propertyNames", "contains" };
    for (single_keys) |sk| {
        if (json.get(schema, sk)) |sub| {
            if (try hasLenientCompileError(ctx, sub, depth + 1)) return true;
        }
    }
    if (json.get(schema, "items")) |items_v| {
        if (items_v == .object) {
            if (try hasLenientCompileError(ctx, items_v, depth + 1)) return true;
        } else if (items_v == .array and ctx.draft == .draft07) {
            for (items_v.array.items) |sub| {
                if (try hasLenientCompileError(ctx, sub, depth + 1)) return true;
            }
        }
    }
    return false;
}

fn check(
    ctx: *Context,
    schema: Value,
    v: *Value,
    path: []const u8,
    segs: *std.ArrayList(c.SchemaPathSegment),
    depth: usize,
) Allocator.Error!?c.SchemaIssue {
    const a = ctx.arena;
    if (depth > max_depth) {
        return .{
            .keyword = .other,
            .path = try a.dupe(c.SchemaPathSegment, segs.items),
            .message = try std.fmt.allocPrint(a, "{s} is nested too deeply", .{path}),
        };
    }

    // Boolean schemas: `true` accepts anything, `false` rejects everything.
    if (schema == .bool) {
        if (schema.bool) return null;
        return .{
            .keyword = .other,
            .path = try a.dupe(c.SchemaPathSegment, segs.items),
            .message = try std.fmt.allocPrint(a, "{s} boolean schema is false", .{path}),
        };
    }
    if (schema != .object) return null;

    // 1. `$ref`
    if (json.get(schema, "$ref")) |ref_v| if (ref_v == .string) {
        const ref_str = ref_v.string;
        if (!std.mem.startsWith(u8, ref_str, "#")) {
            return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "unsupported non-local $ref \"{s}\"", .{ref_str}),
            };
        }
        const target = (try resolveLocalRef(a, ctx.root_schema, ref_str)) orelse {
            if (!ctx.strict_schema_errors) {
                ctx.lenient_skip = true;
                return null;
            }
            return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "can't resolve reference {s} from id #", .{ref_str}),
            };
        };
        for (ctx.ref_stack.items) |frame| {
            if (frame.value_ptr == v and std.mem.eql(u8, frame.ref, ref_str)) {
                return .{
                    .keyword = .other,
                    .path = try a.dupe(c.SchemaPathSegment, segs.items),
                    .message = try std.fmt.allocPrint(a, "{s} has circular $ref \"{s}\"", .{ path, ref_str }),
                };
            }
        }
        try ctx.ref_stack.append(a, .{ .ref = ref_str, .value_ptr = v });
        defer _ = ctx.ref_stack.pop();
        if (try check(ctx, target, v, path, segs, depth + 1)) |issue| return issue;
        if (ctx.lenient_skip) return null;
    };

    // 2. `type` (string or array of strings), plus AJV `nullable: true`
    const nullable = json.boolOr(schema, "nullable", false);
    if (json.get(schema, "type")) |type_v| {
        if (try checkType(ctx, type_v, nullable, v, path, segs)) |issue| return issue;
    }

    // 3. `const`
    if (json.get(schema, "const")) |expected| {
        if (!jsonEql(v.*, expected)) {
            return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must be equal to constant", .{path}),
            };
        }
    }

    // 4. `enum` (any JSON type)
    if (json.get(schema, "enum")) |list| if (list == .array) {
        const found = for (list.array.items) |item| {
            if (jsonEql(v.*, item)) break true;
        } else false;
        if (!found) {
            return .{
                .keyword = .@"enum",
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must be equal to one of the allowed values", .{path}),
                .allowed_values = list,
            };
        }
    };

    // 5. Numeric keywords (`minimum`, `maximum`, `exclusiveMinimum`, `exclusiveMaximum`, `multipleOf`)
    if (asNumber(v.*)) |n| {
        if (json.get(schema, "minimum")) |min_v| if (asNumber(min_v)) |min_n| {
            const excl = json.get(schema, "exclusiveMinimum");
            if (excl != null and excl.? == .bool and excl.?.bool) {
                if (n <= min_n) return .{
                    .keyword = .other,
                    .path = try a.dupe(c.SchemaPathSegment, segs.items),
                    .message = try std.fmt.allocPrint(a, "{s} must be > {s}", .{ path, try json.stringify(a, min_v) }),
                };
            } else if (n < min_n) {
                return .{
                    .keyword = .other,
                    .path = try a.dupe(c.SchemaPathSegment, segs.items),
                    .message = try std.fmt.allocPrint(a, "{s} must be >= {s}", .{ path, try json.stringify(a, min_v) }),
                };
            }
        };
        if (json.get(schema, "exclusiveMinimum")) |ex_min| if (asNumber(ex_min)) |min_n| {
            if (n <= min_n) return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must be > {s}", .{ path, try json.stringify(a, ex_min) }),
            };
        };
        if (json.get(schema, "maximum")) |max_v| if (asNumber(max_v)) |max_n| {
            const excl = json.get(schema, "exclusiveMaximum");
            if (excl != null and excl.? == .bool and excl.?.bool) {
                if (n >= max_n) return .{
                    .keyword = .other,
                    .path = try a.dupe(c.SchemaPathSegment, segs.items),
                    .message = try std.fmt.allocPrint(a, "{s} must be < {s}", .{ path, try json.stringify(a, max_v) }),
                };
            } else if (n > max_n) {
                return .{
                    .keyword = .other,
                    .path = try a.dupe(c.SchemaPathSegment, segs.items),
                    .message = try std.fmt.allocPrint(a, "{s} must be <= {s}", .{ path, try json.stringify(a, max_v) }),
                };
            }
        };
        if (json.get(schema, "exclusiveMaximum")) |ex_max| if (asNumber(ex_max)) |max_n| {
            if (n >= max_n) return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must be < {s}", .{ path, try json.stringify(a, ex_max) }),
            };
        };
        if (json.get(schema, "multipleOf")) |mult_v| if (asNumber(mult_v)) |m| {
            if (!isMultipleOf(v.*, mult_v, n, m)) return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must be multiple of {s}", .{ path, try json.stringify(a, mult_v) }),
            };
        };
    }

    // 6. String keywords (`minLength`, `maxLength`, `pattern`)
    if (v.* == .string) {
        const s = v.string;
        if (json.get(schema, "minLength")) |min_l| if (asNonNegInt(min_l)) |min_cp| {
            if (utf8CodePointCount(s) < min_cp) return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must NOT have fewer than {d} characters", .{ path, min_cp }),
            };
        };
        if (json.get(schema, "maxLength")) |max_l| if (asNonNegInt(max_l)) |max_cp| {
            if (utf8CodePointCount(s) > max_cp) return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must NOT have more than {d} characters", .{ path, max_cp }),
            };
        };
        if (json.get(schema, "pattern")) |pat_v| if (pat_v == .string) {
            const runner = ctx.re_cache.get() orelse return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} pattern engine unavailable", .{path}),
            };
            switch (runner.testMatch(pat_v.string, "u", s)) {
                .matched => {},
                .no_match => return .{
                    .keyword = .other,
                    .path = try a.dupe(c.SchemaPathSegment, segs.items),
                    .message = try std.fmt.allocPrint(a, "{s} must match pattern \"{s}\"", .{ path, pat_v.string }),
                },
                .invalid_pattern => {
                    if (!ctx.strict_schema_errors) {
                        ctx.lenient_skip = true;
                        return null;
                    }
                    return .{
                        .keyword = .other,
                        .path = try a.dupe(c.SchemaPathSegment, segs.items),
                        .message = try std.fmt.allocPrint(a, "{s} has invalid pattern \"{s}\"", .{ path, pat_v.string }),
                    };
                },
                .timeout => return .{
                    .keyword = .other,
                    .path = try a.dupe(c.SchemaPathSegment, segs.items),
                    .message = try std.fmt.allocPrint(a, "{s} pattern \"{s}\" timed out", .{ path, pat_v.string }),
                },
                .@"error" => return .{
                    .keyword = .other,
                    .path = try a.dupe(c.SchemaPathSegment, segs.items),
                    .message = try std.fmt.allocPrint(a, "{s} pattern \"{s}\" evaluation failed", .{ path, pat_v.string }),
                },
            }
        };
    }

    // 7. `format` (string and numeric formats via `ajv-formats`)
    if (json.get(schema, "format")) |fmt_v| if (fmt_v == .string) {
        switch (formats.checkFormat(fmt_v.string, v.*, &ctx.re_cache)) {
            .valid, .unknown_format => {},
            .invalid => return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must match format \"{s}\"", .{ path, fmt_v.string }),
            },
            .regex_timeout => return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} format \"{s}\" timed out", .{ path, fmt_v.string }),
            },
        }
    };

    // 8. Array keywords (`minItems`, `maxItems`, `uniqueItems`, `prefixItems`, `items`, `additionalItems`, `contains`)
    if (v.* == .array) {
        if (try checkArray(ctx, schema, v, path, segs, depth)) |issue| return issue;
    }

    // 9. Object keywords (`required`, `minProperties`, `maxProperties`, `properties`, `patternProperties`, `additionalProperties`, `propertyNames`, `dependencies`, `dependentRequired`, `dependentSchemas`)
    if (v.* == .object) {
        if (try checkObject(ctx, schema, v, path, segs, depth)) |issue| return issue;
    }

    // 10. Combinators (`allOf`, `anyOf`, `oneOf`, `not`, `if`/`then`/`else`)
    if (try checkCombinators(ctx, schema, v, path, segs, depth)) |issue| return issue;

    return null;
}

fn checkType(
    ctx: *Context,
    type_v: Value,
    nullable: bool,
    v: *Value,
    path: []const u8,
    segs: *std.ArrayList(c.SchemaPathSegment),
) Allocator.Error!?c.SchemaIssue {
    const a = ctx.arena;
    if (nullable and v.* == .null) return null;

    if (type_v == .string) {
        const want = type_v.string;
        if (want.len == 0) return null;
        if (matchesType(want, v.*)) {
            if (ctx.coerce) normalizeMatchedNumber(want, v);
            return null;
        }
        if (ctx.coerce and try coerce(a, want, v)) return null;
        return .{
            .keyword = .type,
            .path = try a.dupe(c.SchemaPathSegment, segs.items),
            .message = try std.fmt.allocPrint(a, "{s} must be {s}", .{ path, want }),
            .expected_type = want,
        };
    }

    if (type_v == .array) {
        // First check native match without coercion so e.g. `123` stays a number for `["string", "number"]`.
        for (type_v.array.items) |entry| {
            if (entry == .string and matchesType(entry.string, v.*)) {
                if (ctx.coerce) normalizeMatchedNumber(entry.string, v);
                return null;
            }
        }
        if (ctx.coerce) {
            for (type_v.array.items) |entry| {
                if (entry == .string and try coerce(a, entry.string, v)) return null;
            }
        }
        var expected: std.ArrayList(u8) = .empty;
        for (type_v.array.items) |entry| {
            if (entry != .string) continue;
            if (expected.items.len > 0) try expected.append(a, ',');
            try expected.appendSlice(a, entry.string);
        }
        return .{
            .keyword = .type,
            .path = try a.dupe(c.SchemaPathSegment, segs.items),
            .message = try std.fmt.allocPrint(a, "{s} must be {s}", .{ path, expected.items }),
            .expected_type = expected.items,
        };
    }

    return null;
}

fn checkArray(
    ctx: *Context,
    schema: Value,
    v: *Value,
    path: []const u8,
    segs: *std.ArrayList(c.SchemaPathSegment),
    depth: usize,
) Allocator.Error!?c.SchemaIssue {
    const a = ctx.arena;
    const len = v.array.items.len;

    if (json.get(schema, "minItems")) |min_v| if (asNonNegInt(min_v)) |min_n| {
        if (len < min_n) return .{
            .keyword = .other,
            .path = try a.dupe(c.SchemaPathSegment, segs.items),
            .message = try std.fmt.allocPrint(a, "{s} must NOT have fewer than {d} items", .{ path, min_n }),
        };
    };
    if (json.get(schema, "maxItems")) |max_v| if (asNonNegInt(max_v)) |max_n| {
        if (len > max_n) return .{
            .keyword = .other,
            .path = try a.dupe(c.SchemaPathSegment, segs.items),
            .message = try std.fmt.allocPrint(a, "{s} must NOT have more than {d} items", .{ path, max_n }),
        };
    };

    if (json.boolOr(schema, "uniqueItems", false) and len > 1) {
        if (try findDuplicateItem(a, v.array.items)) |dup| {
            return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must NOT have duplicate items (items ## {d} and {d} are identical)", .{ path, dup.first, dup.second }),
            };
        }
    }

    // Tuple / element validation (differs between Draft-2020-12 and Draft-07).
    if (ctx.draft == .draft2020_12) {
        var prefix_len: usize = 0;
        if (json.get(schema, "prefixItems")) |prefix_v| if (prefix_v == .array) {
            prefix_len = prefix_v.array.items.len;
            const check_n = @min(len, prefix_len);
            for (0..check_n) |i| {
                try segs.append(a, .{ .index = i });
                defer _ = segs.pop();
                if (try check(ctx, prefix_v.array.items[i], &v.array.items[i], try std.fmt.allocPrint(a, "{s}/{d}", .{ path, i }), segs, depth + 1)) |p| return p;
                if (ctx.lenient_skip) return null;
            }
        };
        if (json.get(schema, "items")) |items_v| {
            if (items_v == .bool) {
                if (!items_v.bool and len > prefix_len) {
                    if (prefix_len > 0) {
                        return .{
                            .keyword = .other,
                            .path = try a.dupe(c.SchemaPathSegment, segs.items),
                            .message = try std.fmt.allocPrint(a, "{s} must NOT have more than {d} items", .{ path, prefix_len }),
                        };
                    }
                    try segs.append(a, .{ .index = 0 });
                    defer _ = segs.pop();
                    return .{
                        .keyword = .other,
                        .path = try a.dupe(c.SchemaPathSegment, segs.items),
                        .message = try std.fmt.allocPrint(a, "{s}/0 boolean schema is false", .{path}),
                    };
                }
            } else if (items_v == .object) {
                for (prefix_len..len) |i| {
                    try segs.append(a, .{ .index = i });
                    defer _ = segs.pop();
                    if (try check(ctx, items_v, &v.array.items[i], try std.fmt.allocPrint(a, "{s}/{d}", .{ path, i }), segs, depth + 1)) |p| return p;
                    if (ctx.lenient_skip) return null;
                }
            }
        }
    } else {
        // Draft-07: `items` is a single schema/boolean OR a tuple array paired with `additionalItems`.
        if (json.get(schema, "items")) |items_v| {
            if (items_v == .array) {
                const tuple_len = items_v.array.items.len;
                const check_n = @min(len, tuple_len);
                for (0..check_n) |i| {
                    try segs.append(a, .{ .index = i });
                    defer _ = segs.pop();
                    if (try check(ctx, items_v.array.items[i], &v.array.items[i], try std.fmt.allocPrint(a, "{s}/{d}", .{ path, i }), segs, depth + 1)) |p| return p;
                    if (ctx.lenient_skip) return null;
                }
                if (len > tuple_len) {
                    if (json.get(schema, "additionalItems")) |add_v| {
                        if (add_v == .bool) {
                            if (!add_v.bool) return .{
                                .keyword = .other,
                                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                                .message = try std.fmt.allocPrint(a, "{s} must NOT have more than {d} items", .{ path, tuple_len }),
                            };
                        } else if (add_v == .object) {
                            for (tuple_len..len) |i| {
                                try segs.append(a, .{ .index = i });
                                defer _ = segs.pop();
                                if (try check(ctx, add_v, &v.array.items[i], try std.fmt.allocPrint(a, "{s}/{d}", .{ path, i }), segs, depth + 1)) |p| return p;
                                if (ctx.lenient_skip) return null;
                            }
                        }
                    }
                }
            } else if (items_v == .bool or items_v == .object) {
                for (v.array.items, 0..) |*x, i| {
                    try segs.append(a, .{ .index = i });
                    defer _ = segs.pop();
                    if (try check(ctx, items_v, x, try std.fmt.allocPrint(a, "{s}/{d}", .{ path, i }), segs, depth + 1)) |p| return p;
                    if (ctx.lenient_skip) return null;
                }
            }
        }
    }

    // `contains` (+ Draft-2020-12 `minContains` / `maxContains`)
    if (json.get(schema, "contains")) |contains_schema| {
        const min_c: usize = if (ctx.draft == .draft2020_12)
            (if (json.get(schema, "minContains")) |mc| asNonNegInt(mc) orelse 1 else 1)
        else
            1;
        const max_c: ?usize = if (ctx.draft == .draft2020_12)
            (if (json.get(schema, "maxContains")) |xc| asNonNegInt(xc) else null)
        else
            null;
        var matched_count: usize = 0;
        for (v.array.items, 0..) |item, i| {
            var trial = try json.clone(a, item);
            try segs.append(a, .{ .index = i });
            defer _ = segs.pop();
            const prev_coerce = ctx.coerce;
            ctx.coerce = false;
            defer ctx.coerce = prev_coerce;
            const err = try check(ctx, contains_schema, &trial, try std.fmt.allocPrint(a, "{s}/{d}", .{ path, i }), segs, depth + 1);
            if (ctx.lenient_skip) return null;
            if (err == null) matched_count += 1;
        }
        if (matched_count < min_c) {
            return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must contain at least {d} valid item(s)", .{ path, min_c }),
            };
        }
        if (max_c) |mx| {
            if (matched_count > mx) {
                return .{
                    .keyword = .other,
                    .path = try a.dupe(c.SchemaPathSegment, segs.items),
                    .message = try std.fmt.allocPrint(a, "{s} must contain at most {d} valid item(s)", .{ path, mx }),
                };
            }
        }
    }

    return null;
}

fn checkObject(
    ctx: *Context,
    schema: Value,
    v: *Value,
    path: []const u8,
    segs: *std.ArrayList(c.SchemaPathSegment),
    depth: usize,
) Allocator.Error!?c.SchemaIssue {
    const a = ctx.arena;
    const prop_count = v.object.count();

    if (json.get(schema, "minProperties")) |min_v| if (asNonNegInt(min_v)) |min_n| {
        if (prop_count < min_n) return .{
            .keyword = .other,
            .path = try a.dupe(c.SchemaPathSegment, segs.items),
            .message = try std.fmt.allocPrint(a, "{s} must NOT have fewer than {d} properties", .{ path, min_n }),
        };
    };
    if (json.get(schema, "maxProperties")) |max_v| if (asNonNegInt(max_v)) |max_n| {
        if (prop_count > max_n) return .{
            .keyword = .other,
            .path = try a.dupe(c.SchemaPathSegment, segs.items),
            .message = try std.fmt.allocPrint(a, "{s} must NOT have more than {d} properties", .{ path, max_n }),
        };
    };

    for (json.arr(schema, "required")) |name| {
        if (name == .string and v.object.get(name.string) == null) {
            return .{
                .keyword = .required,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must have required property '{s}'", .{ path, name.string }),
                .missing_property = name.string,
            };
        }
    }

    // `propertyNames`
    if (json.get(schema, "propertyNames")) |pn_schema| {
        const prev_coerce = ctx.coerce;
        ctx.coerce = false;
        defer ctx.coerce = prev_coerce;
        for (v.object.keys()) |key| {
            var key_val: Value = .{ .string = key };
            if (try check(ctx, pn_schema, &key_val, path, segs, depth + 1)) |_| {
                return .{
                    .keyword = .other,
                    .path = try a.dupe(c.SchemaPathSegment, segs.items),
                    .message = try std.fmt.allocPrint(a, "{s} property name must be valid", .{path}),
                };
            }
            if (ctx.lenient_skip) return null;
        }
    }

    const properties = if (json.get(schema, "properties")) |p| (if (p == .object) p else null) else null;
    const pattern_props = if (json.get(schema, "patternProperties")) |pp| (if (pp == .object) pp else null) else null;
    const add_props = json.get(schema, "additionalProperties");

    // Check `additionalProperties: false` first when no `patternProperties` exist
    // (preserves exact error priority of existing `schema.zig` & AJV).
    if (add_props != null and add_props.? == .bool and !add_props.?.bool) {
        for (v.object.keys()) |key| {
            if (properties != null and properties.?.object.get(key) != null) continue;
            if (pattern_props != null) {
                const matched = try matchesAnyPatternProp(ctx, pattern_props.?, key, path, segs);
                if (ctx.lenient_skip) return null;
                if (matched.issue) |iss| return iss;
                if (matched.matched) continue;
            }
            return .{
                .keyword = .additionalProperties,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try formatUnexpectedParameter(a, segs.items, key),
            };
        }
    }

    // Check declared `properties` in schema order (matches existing `schema.zig`).
    if (properties) |props| {
        for (props.object.keys(), props.object.values()) |key, sub| {
            const x = v.object.getPtr(key) orelse continue;
            try segs.append(a, .{ .key = key });
            defer _ = segs.pop();
            if (try check(ctx, sub, x, try appendPointer(a, path, key), segs, depth + 1)) |p| return p;
            if (ctx.lenient_skip) return null;
        }
    }

    // Check `patternProperties` and schema-valued `additionalProperties`.
    if (pattern_props != null or (add_props != null and add_props.? == .object)) {
        for (v.object.keys()) |key| {
            const x = v.object.getPtr(key).?;
            const in_props = properties != null and properties.?.object.get(key) != null;
            var matched_pat = false;
            if (pattern_props) |pp| {
                for (pp.object.keys(), pp.object.values()) |pat, sub| {
                    const runner = ctx.re_cache.get() orelse return .{
                        .keyword = .other,
                        .path = try a.dupe(c.SchemaPathSegment, segs.items),
                        .message = try std.fmt.allocPrint(a, "{s} pattern engine unavailable", .{path}),
                    };
                    switch (runner.testMatch(pat, "u", key)) {
                        .matched => {
                            matched_pat = true;
                            try segs.append(a, .{ .key = key });
                            defer _ = segs.pop();
                            if (try check(ctx, sub, x, try appendPointer(a, path, key), segs, depth + 1)) |p| return p;
                            if (ctx.lenient_skip) return null;
                        },
                        .no_match => {},
                        .invalid_pattern => {
                            if (!ctx.strict_schema_errors) {
                                ctx.lenient_skip = true;
                                return null;
                            }
                            return .{
                                .keyword = .other,
                                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                                .message = try std.fmt.allocPrint(a, "{s} has invalid patternProperties \"{s}\"", .{ path, pat }),
                            };
                        },
                        .timeout => return .{
                            .keyword = .other,
                            .path = try a.dupe(c.SchemaPathSegment, segs.items),
                            .message = try std.fmt.allocPrint(a, "{s} patternProperties \"{s}\" timed out", .{ path, pat }),
                        },
                        .@"error" => return .{
                            .keyword = .other,
                            .path = try a.dupe(c.SchemaPathSegment, segs.items),
                            .message = try std.fmt.allocPrint(a, "{s} patternProperties \"{s}\" evaluation failed", .{ path, pat }),
                        },
                    }
                }
            }
            if (!in_props and !matched_pat) {
                if (add_props) |ap| if (ap == .object) {
                    try segs.append(a, .{ .key = key });
                    defer _ = segs.pop();
                    if (try check(ctx, ap, x, try appendPointer(a, path, key), segs, depth + 1)) |p| return p;
                    if (ctx.lenient_skip) return null;
                };
            }
        }
    }

    // `dependencies` (Draft-07 and Ajv2020)
    if (json.get(schema, "dependencies")) |deps| if (deps == .object) {
        for (deps.object.keys(), deps.object.values()) |key, dep| {
            if (v.object.get(key) == null) continue;
            if (dep == .array) {
                for (dep.array.items) |req| {
                    if (req == .string and v.object.get(req.string) == null) {
                        return .{
                            .keyword = .other,
                            .path = try a.dupe(c.SchemaPathSegment, segs.items),
                            .message = try std.fmt.allocPrint(a, "{s} must have property {s} when property {s} is present", .{ path, req.string, key }),
                        };
                    }
                }
            } else if (dep == .object or dep == .bool) {
                if (try check(ctx, dep, v, path, segs, depth + 1)) |p| return p;
                if (ctx.lenient_skip) return null;
            }
        }
    };

    // `dependentRequired` and `dependentSchemas` (Draft-2020-12)
    if (ctx.draft == .draft2020_12) {
        if (json.get(schema, "dependentRequired")) |dr| if (dr == .object) {
            for (dr.object.keys(), dr.object.values()) |key, reqs| {
                if (v.object.get(key) == null or reqs != .array) continue;
                for (reqs.array.items) |req| {
                    if (req == .string and v.object.get(req.string) == null) {
                        return .{
                            .keyword = .other,
                            .path = try a.dupe(c.SchemaPathSegment, segs.items),
                            .message = try std.fmt.allocPrint(a, "{s} must have property {s} when property {s} is present", .{ path, req.string, key }),
                        };
                    }
                }
            }
        };
        if (json.get(schema, "dependentSchemas")) |ds| if (ds == .object) {
            for (ds.object.keys(), ds.object.values()) |key, sub| {
                if (v.object.get(key) == null) continue;
                if (try check(ctx, sub, v, path, segs, depth + 1)) |p| return p;
                if (ctx.lenient_skip) return null;
            }
        };
    }

    return null;
}

const PatternMatchOutcome = struct {
    matched: bool = false,
    issue: ?c.SchemaIssue = null,
};

fn matchesAnyPatternProp(
    ctx: *Context,
    pattern_props: Value,
    key: []const u8,
    path: []const u8,
    segs: *std.ArrayList(c.SchemaPathSegment),
) Allocator.Error!PatternMatchOutcome {
    const a = ctx.arena;
    for (pattern_props.object.keys()) |pat| {
        const runner = ctx.re_cache.get() orelse return .{ .issue = .{
            .keyword = .other,
            .path = try a.dupe(c.SchemaPathSegment, segs.items),
            .message = try std.fmt.allocPrint(a, "{s} pattern engine unavailable", .{path}),
        } };
        switch (runner.testMatch(pat, "u", key)) {
            .matched => return .{ .matched = true },
            .no_match => {},
            .invalid_pattern => {
                if (!ctx.strict_schema_errors) {
                    ctx.lenient_skip = true;
                    return .{ .matched = true };
                }
                return .{ .issue = .{
                    .keyword = .other,
                    .path = try a.dupe(c.SchemaPathSegment, segs.items),
                    .message = try std.fmt.allocPrint(a, "{s} has invalid patternProperties \"{s}\"", .{ path, pat }),
                } };
            },
            .timeout => return .{ .issue = .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} patternProperties \"{s}\" timed out", .{ path, pat }),
            } },
            .@"error" => return .{ .issue = .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} patternProperties \"{s}\" evaluation failed", .{ path, pat }),
            } },
        }
    }
    return .{ .matched = false };
}

fn checkCombinators(
    ctx: *Context,
    schema: Value,
    v: *Value,
    path: []const u8,
    segs: *std.ArrayList(c.SchemaPathSegment),
    depth: usize,
) Allocator.Error!?c.SchemaIssue {
    const a = ctx.arena;

    // `allOf`
    if (json.get(schema, "allOf")) |all_v| if (all_v == .array) {
        for (all_v.array.items) |sub| {
            if (try check(ctx, sub, v, path, segs, depth + 1)) |p| return p;
            if (ctx.lenient_skip) return null;
        }
    };

    // `anyOf`
    if (json.get(schema, "anyOf")) |any_v| if (any_v == .array) {
        var matched = false;
        for (any_v.array.items) |sub| {
            var trial = try json.clone(a, v.*);
            const err = try check(ctx, sub, &trial, path, segs, depth + 1);
            if (ctx.lenient_skip) return null;
            if (err == null) {
                v.* = trial;
                matched = true;
                break;
            }
        }
        if (!matched) {
            return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must match a schema in anyOf", .{path}),
            };
        }
    };

    // `oneOf`
    if (json.get(schema, "oneOf")) |one_v| if (one_v == .array) {
        var matches: usize = 0;
        var winner: ?Value = null;
        for (one_v.array.items) |sub| {
            var trial = try json.clone(a, v.*);
            const err = try check(ctx, sub, &trial, path, segs, depth + 1);
            if (ctx.lenient_skip) return null;
            if (err == null) {
                matches += 1;
                if (matches == 1) winner = trial;
                if (matches > 1) break;
            }
        }
        if (matches != 1) {
            return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must match exactly one schema in oneOf", .{path}),
            };
        }
        if (winner) |w| v.* = w;
    };

    // `not` (evaluated on a clone without mutating `v`)
    if (json.get(schema, "not")) |not_schema| {
        var trial = try json.clone(a, v.*);
        const err = try check(ctx, not_schema, &trial, path, segs, depth + 1);
        if (ctx.lenient_skip) return null;
        if (err == null) {
            return .{
                .keyword = .other,
                .path = try a.dupe(c.SchemaPathSegment, segs.items),
                .message = try std.fmt.allocPrint(a, "{s} must NOT be valid", .{path}),
            };
        }
    }

    // `if` / `then` / `else`
    if (json.get(schema, "if")) |if_schema| {
        const then_schema = json.get(schema, "then");
        const else_schema = json.get(schema, "else");
        if (then_schema != null or else_schema != null) {
            var trial = try json.clone(a, v.*);
            const if_err = try check(ctx, if_schema, &trial, path, segs, depth + 1);
            if (ctx.lenient_skip) return null;
            if (if_err == null) {
                if (then_schema) |ts| {
                    if (try check(ctx, ts, v, path, segs, depth + 1)) |p| return p;
                    if (ctx.lenient_skip) return null;
                }
            } else {
                if (else_schema) |es| {
                    if (try check(ctx, es, v, path, segs, depth + 1)) |p| return p;
                    if (ctx.lenient_skip) return null;
                }
            }
        }
    }

    return null;
}

// ---- schema self-validation (Draft-07 & Draft-2020-12 meta-schema) ----------

fn validateSchemaInner(arena: Allocator, schema: Value, draft: Draft, depth: usize) Allocator.Error!?[]const u8 {
    return validateSchemaNode(arena, schema, draft, "data", depth);
}

fn validateSchemaNode(
    arena: Allocator,
    schema: Value,
    draft: Draft,
    path: []const u8,
    depth: usize,
) Allocator.Error!?[]const u8 {
    if (depth > max_depth) return try std.fmt.allocPrint(arena, "{s} is nested too deeply", .{path});
    if (schema == .bool) return null;
    if (schema != .object) {
        return try std.fmt.allocPrint(arena, "{s} must be object,boolean", .{path});
    }

    for (schema.object.keys(), schema.object.values()) |k, v| {
        if (isUnsupportedStandardKeyword(k)) {
            return try std.fmt.allocPrint(arena, "unsupported schema keyword \"{s}\"", .{k});
        }
        if (std.mem.eql(u8, k, "$schema")) {
            if (v != .string) return try std.fmt.allocPrint(arena, "{s}/$schema must be string", .{path});
        } else if (std.mem.eql(u8, k, "$id") or std.mem.eql(u8, k, "id")) {
            if (v != .string) return try std.fmt.allocPrint(arena, "{s}/{s} must be string", .{ path, k });
        } else if (std.mem.eql(u8, k, "$ref")) {
            if (v != .string) return try std.fmt.allocPrint(arena, "{s}/$ref must be string", .{path});
            if (!std.mem.startsWith(u8, v.string, "#")) {
                return try std.fmt.allocPrint(arena, "unsupported non-local $ref \"{s}\"", .{v.string});
            }
        } else if (std.mem.eql(u8, k, "$comment") or std.mem.eql(u8, k, "title") or std.mem.eql(u8, k, "description") or std.mem.eql(u8, k, "format")) {
            if (v != .string) return try std.fmt.allocPrint(arena, "{s}/{s} must be string", .{ path, k });
        } else if (std.mem.eql(u8, k, "type")) {
            if (try validateTypeKeyword(arena, v, try appendPointer(arena, path, "type"))) |err| return err;
        } else if (std.mem.eql(u8, k, "enum")) {
            if (v != .array) return try std.fmt.allocPrint(arena, "{s}/enum must be array", .{path});
            if (draft == .draft07 and v.array.items.len == 0) {
                return try std.fmt.allocPrint(arena, "{s}/enum must NOT have fewer than 1 items", .{path});
            }
        } else if (std.mem.eql(u8, k, "multipleOf")) {
            const n = asNumber(v) orelse return try std.fmt.allocPrint(arena, "{s}/multipleOf must be number", .{path});
            if (n <= 0) return try std.fmt.allocPrint(arena, "{s}/multipleOf must be > 0", .{path});
        } else if (std.mem.eql(u8, k, "minimum") or std.mem.eql(u8, k, "maximum")) {
            if (asNumber(v) == null) return try std.fmt.allocPrint(arena, "{s}/{s} must be number", .{ path, k });
        } else if (std.mem.eql(u8, k, "exclusiveMinimum") or std.mem.eql(u8, k, "exclusiveMaximum")) {
            if (asNumber(v) == null) return try std.fmt.allocPrint(arena, "{s}/{s} must be number", .{ path, k });
        } else if (std.mem.eql(u8, k, "minLength") or std.mem.eql(u8, k, "maxLength") or
            std.mem.eql(u8, k, "minItems") or std.mem.eql(u8, k, "maxItems") or
            std.mem.eql(u8, k, "minProperties") or std.mem.eql(u8, k, "maxProperties"))
        {
            if (try validateNonNegIntKeyword(arena, v, try appendPointer(arena, path, k))) |err| return err;
        } else if (std.mem.eql(u8, k, "minContains") or std.mem.eql(u8, k, "maxContains")) {
            if (draft == .draft2020_12) {
                if (try validateNonNegIntKeyword(arena, v, try appendPointer(arena, path, k))) |err| return err;
            }
        } else if (std.mem.eql(u8, k, "pattern")) {
            if (v != .string) return try std.fmt.allocPrint(arena, "{s}/pattern must be string", .{path});
        } else if (std.mem.eql(u8, k, "uniqueItems") or std.mem.eql(u8, k, "readOnly") or
            std.mem.eql(u8, k, "writeOnly") or std.mem.eql(u8, k, "deprecated") or std.mem.eql(u8, k, "nullable"))
        {
            if (v != .bool) return try std.fmt.allocPrint(arena, "{s}/{s} must be boolean", .{ path, k });
        } else if (std.mem.eql(u8, k, "required")) {
            if (try validateStringSetKeyword(arena, v, try appendPointer(arena, path, "required"))) |err| return err;
        } else if (std.mem.eql(u8, k, "properties") or std.mem.eql(u8, k, "patternProperties") or
            std.mem.eql(u8, k, "$defs") or std.mem.eql(u8, k, "definitions"))
        {
            if (v != .object) return try std.fmt.allocPrint(arena, "{s}/{s} must be object", .{ path, k });
            const base = try appendPointer(arena, path, k);
            for (v.object.keys(), v.object.values()) |pk, pv| {
                if (try validateSchemaNode(arena, pv, draft, try appendPointer(arena, base, pk), depth + 1)) |err| return err;
            }
        } else if (std.mem.eql(u8, k, "dependentSchemas")) {
            if (draft == .draft2020_12) {
                if (v != .object) return try std.fmt.allocPrint(arena, "{s}/dependentSchemas must be object", .{path});
                const base = try appendPointer(arena, path, k);
                for (v.object.keys(), v.object.values()) |pk, pv| {
                    if (try validateSchemaNode(arena, pv, draft, try appendPointer(arena, base, pk), depth + 1)) |err| return err;
                }
            }
        } else if (std.mem.eql(u8, k, "dependentRequired")) {
            if (draft == .draft2020_12) {
                if (v != .object) return try std.fmt.allocPrint(arena, "{s}/dependentRequired must be object", .{path});
                const base = try appendPointer(arena, path, k);
                for (v.object.keys(), v.object.values()) |pk, pv| {
                    if (try validateStringSetKeyword(arena, pv, try appendPointer(arena, base, pk))) |err| return err;
                }
            }
        } else if (std.mem.eql(u8, k, "dependencies")) {
            if (v != .object) return try std.fmt.allocPrint(arena, "{s}/dependencies must be object", .{path});
            const base = try appendPointer(arena, path, k);
            for (v.object.keys(), v.object.values()) |pk, pv| {
                const sub_path = try appendPointer(arena, base, pk);
                if (pv == .array) {
                    if (try validateStringSetKeyword(arena, pv, sub_path)) |err| return err;
                } else {
                    if (try validateSchemaNode(arena, pv, draft, sub_path, depth + 1)) |err| return err;
                }
            }
        } else if (std.mem.eql(u8, k, "additionalProperties") or std.mem.eql(u8, k, "not") or
            std.mem.eql(u8, k, "if") or std.mem.eql(u8, k, "then") or std.mem.eql(u8, k, "else") or
            std.mem.eql(u8, k, "propertyNames") or std.mem.eql(u8, k, "contains"))
        {
            if (try validateSchemaNode(arena, v, draft, try appendPointer(arena, path, k), depth + 1)) |err| return err;
        } else if (std.mem.eql(u8, k, "additionalItems")) {
            if (draft == .draft07) {
                if (try validateSchemaNode(arena, v, draft, try appendPointer(arena, path, k), depth + 1)) |err| return err;
            }
        } else if (std.mem.eql(u8, k, "prefixItems")) {
            if (draft == .draft2020_12) {
                if (try validateSchemaArrayKeyword(arena, v, draft, try appendPointer(arena, path, k), depth + 1)) |err| return err;
            }
        } else if (std.mem.eql(u8, k, "items")) {
            const sub_path = try appendPointer(arena, path, k);
            if (draft == .draft2020_12) {
                if (try validateSchemaNode(arena, v, draft, sub_path, depth + 1)) |err| return err;
            } else {
                if (v == .array) {
                    if (try validateSchemaArrayKeyword(arena, v, draft, sub_path, depth + 1)) |err| return err;
                } else {
                    if (try validateSchemaNode(arena, v, draft, sub_path, depth + 1)) |err| return err;
                }
            }
        } else if (std.mem.eql(u8, k, "allOf") or std.mem.eql(u8, k, "anyOf") or std.mem.eql(u8, k, "oneOf")) {
            if (try validateSchemaArrayKeyword(arena, v, draft, try appendPointer(arena, path, k), depth + 1)) |err| return err;
        } else if (std.mem.eql(u8, k, "examples")) {
            if (v != .array) return try std.fmt.allocPrint(arena, "{s}/examples must be array", .{path});
        }
    }
    return null;
}

fn isValidSimpleType(s: []const u8) bool {
    const Kind = enum { array, boolean, integer, null, number, object, string };
    return std.meta.stringToEnum(Kind, s) != null;
}

fn validateTypeKeyword(arena: Allocator, v: Value, path: []const u8) Allocator.Error!?[]const u8 {
    if (v == .string) {
        if (!isValidSimpleType(v.string)) {
            return try std.fmt.allocPrint(arena, "{s} must be equal to one of the allowed values", .{path});
        }
        return null;
    }
    if (v == .array) {
        if (v.array.items.len == 0) {
            return try std.fmt.allocPrint(arena, "{s} must NOT have fewer than 1 items", .{path});
        }
        for (v.array.items, 0..) |item, i| {
            if (item != .string or !isValidSimpleType(item.string)) {
                return try std.fmt.allocPrint(arena, "{s}/{d} must be equal to one of the allowed values", .{ path, i });
            }
            for (v.array.items[0..i], 0..) |prev, j| {
                if (prev == .string and std.mem.eql(u8, prev.string, item.string)) {
                    return try std.fmt.allocPrint(arena, "{s} must NOT have duplicate items (items ## {d} and {d} are identical)", .{ path, j, i });
                }
            }
        }
        return null;
    }
    return try std.fmt.allocPrint(arena, "{s} must be string,array", .{path});
}

fn validateNonNegIntKeyword(arena: Allocator, v: Value, path: []const u8) Allocator.Error!?[]const u8 {
    switch (v) {
        .integer => |n| {
            if (n < 0) return try std.fmt.allocPrint(arena, "{s} must be >= 0", .{path});
            return null;
        },
        .float => |f| {
            if (!std.math.isFinite(f) or @trunc(f) != f) return try std.fmt.allocPrint(arena, "{s} must be integer", .{path});
            if (f < 0) return try std.fmt.allocPrint(arena, "{s} must be >= 0", .{path});
            return null;
        },
        else => return try std.fmt.allocPrint(arena, "{s} must be integer", .{path}),
    }
}

fn validateStringSetKeyword(arena: Allocator, v: Value, path: []const u8) Allocator.Error!?[]const u8 {
    if (v != .array) return try std.fmt.allocPrint(arena, "{s} must be array", .{path});
    for (v.array.items, 0..) |item, i| {
        if (item != .string) return try std.fmt.allocPrint(arena, "{s}/{d} must be string", .{ path, i });
        for (v.array.items[0..i], 0..) |prev, j| {
            if (prev == .string and std.mem.eql(u8, prev.string, item.string)) {
                return try std.fmt.allocPrint(arena, "{s} must NOT have duplicate items (items ## {d} and {d} are identical)", .{ path, j, i });
            }
        }
    }
    return null;
}

fn validateSchemaArrayKeyword(
    arena: Allocator,
    v: Value,
    draft: Draft,
    path: []const u8,
    depth: usize,
) Allocator.Error!?[]const u8 {
    if (v != .array) return try std.fmt.allocPrint(arena, "{s} must be array", .{path});
    if (v.array.items.len == 0) return try std.fmt.allocPrint(arena, "{s} must NOT have fewer than 1 items", .{path});
    for (v.array.items, 0..) |item, i| {
        if (try validateSchemaNode(arena, item, draft, try std.fmt.allocPrint(arena, "{s}/{d}", .{ path, i }), depth)) |err| return err;
    }
    return null;
}

// ---- agent schema checks (root object, required ⊆ properties, satisfiability)

fn checkAgentSchemaNode(
    arena: Allocator,
    root: Value,
    node: Value,
    draft: Draft,
    inherited_props: ?Value,
    path: []const u8,
    depth: usize,
) Allocator.Error!?[]const u8 {
    if (depth > max_depth) return try std.fmt.allocPrint(arena, "{s} is nested too deeply", .{path});
    if (node != .object) return null;

    if (json.get(node, "$ref")) |ref_v| if (ref_v == .string) {
        if ((try resolveLocalRef(arena, root, ref_v.string)) == null) {
            return try std.fmt.allocPrint(arena, "{s}: unresolved $ref \"{s}\"", .{ path, ref_v.string });
        }
    };

    const own_props = if (json.get(node, "properties")) |p| (if (p == .object) p else null) else null;

    // Check `required ⊆ properties` (combinator branches may reference enclosing object properties).
    if (json.get(node, "required")) |req_v| if (req_v == .array and req_v.array.items.len > 0) {
        for (req_v.array.items) |entry| {
            if (entry != .string) continue;
            const in_own = own_props != null and own_props.?.object.get(entry.string) != null;
            const in_parent = inherited_props != null and inherited_props.?.object.get(entry.string) != null;
            if (!in_own and !in_parent) {
                return try std.fmt.allocPrint(arena, "{s}: required property '{s}' is not defined in properties", .{ path, entry.string });
            }
        }
    };

    // Check unsatisfiable numeric / length / count bounds (inclusive and exclusive).
    if (json.get(node, "minimum")) |min_v| if (json.get(node, "maximum")) |max_v| {
        if (asNumber(min_v)) |lo| if (asNumber(max_v)) |hi| {
            if (lo > hi) return try std.fmt.allocPrint(arena, "{s}: minimum ({s}) cannot exceed maximum ({s})", .{ path, try json.stringify(arena, min_v), try json.stringify(arena, max_v) });
        };
    };
    if (json.get(node, "exclusiveMinimum")) |min_v| if (json.get(node, "maximum")) |max_v| {
        if (asNumber(min_v)) |lo| if (asNumber(max_v)) |hi| {
            if (lo >= hi) return try std.fmt.allocPrint(arena, "{s}: exclusiveMinimum ({s}) must be less than maximum ({s})", .{ path, try json.stringify(arena, min_v), try json.stringify(arena, max_v) });
        };
    };
    if (json.get(node, "minimum")) |min_v| if (json.get(node, "exclusiveMaximum")) |max_v| {
        if (asNumber(min_v)) |lo| if (asNumber(max_v)) |hi| {
            if (lo >= hi) return try std.fmt.allocPrint(arena, "{s}: minimum ({s}) must be less than exclusiveMaximum ({s})", .{ path, try json.stringify(arena, min_v), try json.stringify(arena, max_v) });
        };
    };
    if (json.get(node, "exclusiveMinimum")) |min_v| if (json.get(node, "exclusiveMaximum")) |max_v| {
        if (asNumber(min_v)) |lo| if (asNumber(max_v)) |hi| {
            if (lo >= hi) return try std.fmt.allocPrint(arena, "{s}: exclusiveMinimum ({s}) must be less than exclusiveMaximum ({s})", .{ path, try json.stringify(arena, min_v), try json.stringify(arena, max_v) });
        };
    };
    if (json.get(node, "minLength")) |min_v| if (json.get(node, "maxLength")) |max_v| {
        if (asNonNegInt(min_v)) |lo| if (asNonNegInt(max_v)) |hi| {
            if (lo > hi) return try std.fmt.allocPrint(arena, "{s}: minLength ({d}) cannot exceed maxLength ({d})", .{ path, lo, hi });
        };
    };
    if (json.get(node, "minItems")) |min_v| if (json.get(node, "maxItems")) |max_v| {
        if (asNonNegInt(min_v)) |lo| if (asNonNegInt(max_v)) |hi| {
            if (lo > hi) return try std.fmt.allocPrint(arena, "{s}: minItems ({d}) cannot exceed maxItems ({d})", .{ path, lo, hi });
        };
    };
    if (json.get(node, "minProperties")) |min_v| if (json.get(node, "maxProperties")) |max_v| {
        if (asNonNegInt(min_v)) |lo| if (asNonNegInt(max_v)) |hi| {
            if (lo > hi) return try std.fmt.allocPrint(arena, "{s}: minProperties ({d}) cannot exceed maxProperties ({d})", .{ path, lo, hi });
        };
    };
    if (json.get(node, "enum")) |enum_v| if (enum_v == .array and enum_v.array.items.len == 0) {
        return try std.fmt.allocPrint(arena, "{s}: enum must not be empty", .{path});
    };

    const same_obj_props = own_props orelse inherited_props;

    // Recurse into child-value containers (reset `inherited_props`).
    const child_map_keys = [_][]const u8{ "properties", "patternProperties", "$defs", "definitions" };
    for (child_map_keys) |mk| {
        if (json.get(node, mk)) |m| if (m == .object) {
            const base = try appendPointer(arena, path, mk);
            for (m.object.keys(), m.object.values()) |pk, pv| {
                if (try checkAgentSchemaNode(arena, root, pv, draft, null, try appendPointer(arena, base, pk), depth + 1)) |err| return err;
            }
        };
    }
    if (json.get(node, "dependentSchemas")) |m| if (m == .object) {
        const base = try appendPointer(arena, path, "dependentSchemas");
        for (m.object.keys(), m.object.values()) |pk, pv| {
            if (try checkAgentSchemaNode(arena, root, pv, draft, same_obj_props, try appendPointer(arena, base, pk), depth + 1)) |err| return err;
        }
    };
    if (json.get(node, "dependencies")) |m| if (m == .object) {
        const base = try appendPointer(arena, path, "dependencies");
        for (m.object.keys(), m.object.values()) |pk, pv| {
            if (pv == .object) {
                if (try checkAgentSchemaNode(arena, root, pv, draft, same_obj_props, try appendPointer(arena, base, pk), depth + 1)) |err| return err;
            }
        }
    };
    // Combinators apply to the same instance, so they inherit the enclosing object's `properties`.
    const combinator_arr_keys = [_][]const u8{ "allOf", "anyOf", "oneOf" };
    for (combinator_arr_keys) |ak| {
        if (json.get(node, ak)) |arr| if (arr == .array) {
            const base = try appendPointer(arena, path, ak);
            for (arr.array.items, 0..) |sub, i| {
                if (try checkAgentSchemaNode(arena, root, sub, draft, same_obj_props, try std.fmt.allocPrint(arena, "{s}/{d}", .{ base, i }), depth + 1)) |err| return err;
            }
        };
    }
    if (draft == .draft2020_12) {
        if (json.get(node, "prefixItems")) |arr| if (arr == .array) {
            const base = try appendPointer(arena, path, "prefixItems");
            for (arr.array.items, 0..) |sub, i| {
                if (try checkAgentSchemaNode(arena, root, sub, draft, null, try std.fmt.allocPrint(arena, "{s}/{d}", .{ base, i }), depth + 1)) |err| return err;
            }
        };
    }
    const same_obj_single_keys = [_][]const u8{ "not", "if", "then", "else" };
    for (same_obj_single_keys) |sk| {
        if (json.get(node, sk)) |sub| {
            if (try checkAgentSchemaNode(arena, root, sub, draft, same_obj_props, try appendPointer(arena, path, sk), depth + 1)) |err| return err;
        }
    }
    const child_single_keys = [_][]const u8{ "additionalProperties", "additionalItems", "propertyNames", "contains" };
    for (child_single_keys) |sk| {
        if (json.get(node, sk)) |sub| {
            if (try checkAgentSchemaNode(arena, root, sub, draft, null, try appendPointer(arena, path, sk), depth + 1)) |err| return err;
        }
    }
    if (json.get(node, "items")) |items_v| {
        const base = try appendPointer(arena, path, "items");
        if (items_v == .object) {
            if (try checkAgentSchemaNode(arena, root, items_v, draft, null, base, depth + 1)) |err| return err;
        } else if (items_v == .array and draft == .draft07) {
            for (items_v.array.items, 0..) |sub, i| {
                if (try checkAgentSchemaNode(arena, root, sub, draft, null, try std.fmt.allocPrint(arena, "{s}/{d}", .{ base, i }), depth + 1)) |err| return err;
            }
        }
    }
    return null;
}

// ---- helpers ----------------------------------------------------------------

fn resolveLocalRef(a: Allocator, root: Value, ref: []const u8) Allocator.Error!?Value {
    if (std.mem.eql(u8, ref, "#")) return root;
    if (!std.mem.startsWith(u8, ref, "#/")) return null;
    var cur = root;
    var it = std.mem.splitScalar(u8, ref[2..], '/');
    while (it.next()) |raw_seg| {
        const seg = (try decodePointerSegment(a, raw_seg)) orelse return null;
        switch (cur) {
            .object => |o| cur = o.get(seg) orelse return null,
            .array => |arr| {
                const idx = std.fmt.parseInt(usize, seg, 10) catch return null;
                if (idx >= arr.items.len) return null;
                cur = arr.items[idx];
            },
            else => return null,
        }
    }
    return cur;
}

fn decodePointerSegment(a: Allocator, raw: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.findScalar(u8, raw, '~') == null and std.mem.findScalar(u8, raw, '%') == null) return raw;
    var out: std.ArrayList(u8) = try .initCapacity(a, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '~') {
            if (i + 1 >= raw.len) return null;
            if (raw[i + 1] == '1') {
                out.appendAssumeCapacity('/');
            } else if (raw[i + 1] == '0') {
                out.appendAssumeCapacity('~');
            } else {
                return null;
            }
            i += 2;
        } else if (raw[i] == '%' and i + 2 < raw.len) {
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch {
                out.appendAssumeCapacity(raw[i]);
                i += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch {
                out.appendAssumeCapacity(raw[i]);
                i += 1;
                continue;
            };
            out.appendAssumeCapacity((hi << 4) | lo);
            i += 3;
        } else {
            out.appendAssumeCapacity(raw[i]);
            i += 1;
        }
    }
    return out.items;
}

fn appendPointer(a: Allocator, base: []const u8, key: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findAny(u8, key, "~/") == null) {
        return std.fmt.allocPrint(a, "{s}/{s}", .{ base, key });
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, base);
    try out.append(a, '/');
    for (key) |ch| switch (ch) {
        '~' => try out.appendSlice(a, "~0"),
        '/' => try out.appendSlice(a, "~1"),
        else => try out.append(a, ch),
    };
    return out.items;
}

fn formatUnexpectedParameter(a: Allocator, segs: []const c.SchemaPathSegment, extra_key: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "An unexpected parameter `");
    for (segs, 0..) |seg, i| {
        switch (seg) {
            .index => |idx| try out.print(a, "[{d}]", .{idx}),
            .key => |k| {
                if (i > 0) try out.append(a, '.');
                try out.appendSlice(a, k);
            },
        }
    }
    if (segs.len > 0) try out.append(a, '.');
    try out.appendSlice(a, extra_key);
    try out.appendSlice(a, "` was provided");
    return out.items;
}

fn utf8CodePointCount(s: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const step = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i += @min(step, s.len - i);
        count += 1;
    }
    return count;
}

const DupPair = struct { first: usize, second: usize };

fn findDuplicateItem(a: Allocator, items: []const Value) Allocator.Error!?DupPair {
    // Fast hash bucket scan so large arrays stay O(n) average instead of O(n^2).
    if (items.len <= 16) {
        for (items, 0..) |x, i| {
            for (items[0..i], 0..) |prev, j| {
                if (jsonEql(prev, x)) return .{ .first = j, .second = i };
            }
        }
        return null;
    }
    var buckets: std.AutoHashMapUnmanaged(u64, std.ArrayList(usize)) = .empty;
    for (items, 0..) |x, i| {
        const h = hashJsonCanonical(x);
        const gop = try buckets.getOrPut(a, h);
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
        } else {
            for (gop.value_ptr.items) |j| {
                if (jsonEql(items[j], x)) return .{ .first = j, .second = i };
            }
        }
        try gop.value_ptr.append(a, i);
    }
    return null;
}

/// Canonical hash that agrees with `jsonEql` (normalizes equal int/float values
/// and hashes object entries independent of key insertion order).
fn hashJsonCanonical(v: Value) u64 {
    return switch (v) {
        .null => 0x9e3779b97f4a7c15,
        .bool => |b| if (b) 0x517cc1b727220a95 else 0x517cc1b727220a94,
        .integer, .float, .number_string => blk: {
            const f = asNumber(v) orelse 0.0;
            const norm: f64 = if (f == 0.0) 0.0 else f; // -0.0 == 0.0
            const bits: u64 = @bitCast(norm);
            break :blk std.hash.Wyhash.hash(1, std.mem.asBytes(&bits));
        },
        .string => |s| std.hash.Wyhash.hash(2, s),
        .array => |arr| blk: {
            var h: u64 = std.hash.Wyhash.hash(3, std.mem.asBytes(&arr.items.len));
            for (arr.items) |item| {
                const ih = hashJsonCanonical(item);
                h = std.hash.Wyhash.hash(h, std.mem.asBytes(&ih));
            }
            break :blk h;
        },
        .object => |o| blk: {
            var acc: u64 = 0x736f6d6570736575 ^ @as(u64, o.count());
            for (o.keys(), o.values()) |k, val| {
                const kh = std.hash.Wyhash.hash(4, k);
                const vh = hashJsonCanonical(val);
                acc +%= std.hash.Wyhash.hash(kh, std.mem.asBytes(&vh));
            }
            break :blk acc;
        },
    };
}

/// JSON structural equality matching JSON Schema / JS semantics:
/// numbers compare numerically (`1 == 1.0`), objects ignore key order,
/// and booleans/null/strings never equal numbers.
pub fn jsonEql(a: Value, b: Value) bool {
    if (a == .number_string or b == .number_string) {
        const na = asNumber(a) orelse return false;
        const nb = asNumber(b) orelse return false;
        return na == nb;
    }
    return json.eql(a, b);
}

fn asNumber(v: Value) ?f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| if (std.math.isFinite(f)) f else null,
        .number_string => |s| blk: {
            const f = std.fmt.parseFloat(f64, s) catch break :blk null;
            break :blk if (std.math.isFinite(f)) f else null;
        },
        else => null,
    };
}

fn asNonNegInt(v: Value) ?usize {
    return switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        .float => |f| if (std.math.isFinite(f) and f >= 0 and @trunc(f) == f and f < 1e15) @intFromFloat(f) else null,
        else => null,
    };
}

fn isMultipleOf(val_v: Value, mult_v: Value, n: f64, m: f64) bool {
    if (!std.math.isFinite(n) or !std.math.isFinite(m) or m <= 0) return false;
    if (val_v == .integer and mult_v == .integer and mult_v.integer > 0) {
        return @rem(val_v.integer, mult_v.integer) == 0;
    }
    const q = n / m;
    if (!std.math.isFinite(q)) return false;
    return q == @trunc(q);
}

fn matchesType(want: []const u8, v: Value) bool {
    const Kind = enum { string, number, integer, boolean, array, object, null };
    return switch (std.meta.stringToEnum(Kind, want) orelse return true) {
        .string => v == .string,
        .number => switch (v) {
            .integer => true,
            .float => |f| std.math.isFinite(f),
            .number_string => |s| blk: {
                const f = std.fmt.parseFloat(f64, s) catch break :blk false;
                break :blk std.math.isFinite(f);
            },
            else => false,
        },
        .integer => switch (v) {
            .integer => true,
            .float => |f| std.math.isFinite(f) and f == @trunc(f),
            .number_string => |s| blk: {
                const f = std.fmt.parseFloat(f64, s) catch break :blk false;
                break :blk std.math.isFinite(f) and f == @trunc(f);
            },
            else => false,
        },
        .boolean => v == .bool,
        .array => v == .array,
        .object => v == .object,
        .null => v == .null,
    };
}

/// Normalizes integral `.float` (such as `2.0`) and `.number_string` into `.integer`
/// when coercing `integer`/`number`, preserving existing tool expectations (e.g. `grep.zig`).
fn normalizeMatchedNumber(want: []const u8, v: *Value) void {
    if (!std.mem.eql(u8, want, "integer") and !std.mem.eql(u8, want, "number")) return;
    switch (v.*) {
        .float => |f| {
            if (std.math.isFinite(f) and f == @trunc(f) and @abs(f) < 9007199254740992.0) {
                v.* = .{ .integer = @intFromFloat(f) };
            }
        },
        .number_string => |s| {
            if (std.fmt.parseInt(i64, s, 10)) |n| {
                v.* = .{ .integer = n };
            } else |_| if (std.fmt.parseFloat(f64, s)) |f| {
                if (std.math.isFinite(f)) {
                    v.* = if (f == @trunc(f) and @abs(f) < 9007199254740992.0)
                        .{ .integer = @intFromFloat(f) }
                    else
                        .{ .float = f };
                }
            } else |_| {}
        },
        else => {},
    }
}

/// Makes `v` a value of the JSON type `want` matching AJV's `coerceTypes: true`.
fn coerce(a: Allocator, want: []const u8, v: *Value) Allocator.Error!bool {
    const Kind = enum { string, number, integer, boolean, array, object, null };
    switch (std.meta.stringToEnum(Kind, want) orelse return true) {
        .string => switch (v.*) {
            .string => {},
            .integer, .float, .number_string, .bool => {
                // Not in one expression: `v` would be half written when read.
                const text = try json.stringify(a, v.*);
                v.* = .{ .string = text };
            },
            .null => v.* = .{ .string = "" },
            else => return false,
        },
        .number, .integer => |kind| {
            const parsed: Value = switch (v.*) {
                .integer => v.*,
                .float => |f| .{ .float = f },
                .number_string => |s| .{ .float = std.fmt.parseFloat(f64, s) catch return false },
                .string => |s| parseJsCoercedNumber(s) orelse return false,
                .bool => |b| .{ .integer = @intFromBool(b) },
                .null => .{ .integer = 0 },
                else => return false,
            };
            // 2.0 is an integer in JSON Schema; large integral floats (>= 2^53) stay `.float` and still satisfy `integer`.
            if (parsed == .float) {
                if (!std.math.isFinite(parsed.float)) return false;
                if (parsed.float == @trunc(parsed.float)) {
                    if (@abs(parsed.float) < 9007199254740992.0) {
                        v.* = .{ .integer = @intFromFloat(parsed.float) };
                    } else {
                        v.* = parsed;
                    }
                } else {
                    if (kind == .integer) return false;
                    v.* = parsed;
                }
            } else {
                v.* = parsed;
            }
        },
        .boolean => switch (v.*) {
            .bool => {},
            .string => |s| v.* = .{ .bool = if (std.mem.eql(u8, s, "true")) true else if (std.mem.eql(u8, s, "false")) false else return false },
            .integer => |n| v.* = .{ .bool = if (n == 1) true else if (n == 0) false else return false },
            .float => |f| v.* = .{ .bool = if (f == 1.0) true else if (f == 0.0) false else return false },
            .null => v.* = .{ .bool = false },
            else => return false,
        },
        .array => return v.* == .array,
        .object => return v.* == .object,
        .null => switch (v.*) {
            .null => {},
            .string => |s| if (s.len == 0) {
                v.* = .null;
            } else return false,
            .integer => |n| if (n == 0) {
                v.* = .null;
            } else return false,
            .float => |f| if (f == 0.0) {
                v.* = .null;
            } else return false,
            .bool => |b| if (!b) {
                v.* = .null;
            } else return false,
            else => return false,
        },
    }
    return true;
}

/// Matches AJV's `coerceTypes` string-to-number conversion:
/// rejects `""`, converts whitespace-only strings to `0` (like JS `+" "`),
/// and parses finite numeric strings.
fn parseJsCoercedNumber(raw: []const u8) ?Value {
    if (raw.len == 0) return null;
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return .{ .integer = 0 };
    if (s.len > 64) return null;
    for (s) |ch| if (!std.ascii.isDigit(ch) and std.mem.findScalar(u8, "+-.eE", ch) == null) return null;
    if (std.fmt.parseInt(i64, s, 10)) |n| return .{ .integer = n } else |_| {}
    const f = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(f)) .{ .float = f } else null;
}

// ---- tests ------------------------------------------------------------------

test "executor schema: messages and conversions match QC" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = try json.parse(a,
        \\{"type":"object","required":["p"],"additionalProperties":false,"properties":{
        \\"p":{"type":"string"},"n":{"type":"integer","minimum":0,"maximum":10},"x":{"type":"number"},
        \\"b":{"type":"boolean"},"m":{"type":"string","enum":["a","b"]},"l":{"type":"array","items":{"type":"integer"}}}}
    );
    const cases = [_][2][]const u8{
        .{ "{}", "params must have required property 'p'" },
        .{ "{\"p\":\"\",\"z\":1}", "An unexpected parameter `z` was provided" },
        .{ "{\"p\":[]}", "params/p must be string" },
        .{ "{\"p\":\"\",\"n\":\"x\"}", "params/n must be integer" },
        .{ "{\"p\":\"\",\"n\":1.5}", "params/n must be integer" },
        .{ "{\"p\":\"\",\"n\":-1}", "params/n must be >= 0" },
        .{ "{\"p\":\"\",\"n\":11}", "params/n must be <= 10" },
        .{ "{\"p\":\"\",\"x\":\"\"}", "params/x must be number" },
        .{ "{\"p\":\"\",\"b\":\"zz\"}", "params/b must be boolean" },
        .{ "{\"p\":\"\",\"m\":\"c\"}", "params/m must be equal to one of the allowed values" },
        .{ "{\"p\":\"\",\"l\":[1,\"q\"]}", "params/l/1 must be integer" },
        .{ "[]", "params must be object" },
    };
    for (cases) |row| {
        var v = try json.parse(a, row[0]);
        try std.testing.expectEqualStrings(row[1], (try validate(a, schema, &v)).?);
    }
    var v = try json.parse(a, "{\"p\":1,\"n\":\"2\",\"x\":\"2.5\",\"b\":\"true\"}");
    try std.testing.expect(try validate(a, schema, &v) == null);
    try std.testing.expectEqualStrings("{\"b\":true,\"n\":2,\"p\":\"1\",\"x\":2.5}", try json.stringify(a, v));
}

test "schema: extended keywords, combinators, refs, unicode, modes, and ReDoS" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // additionalProperties nested path with escaped characters and numeric keys
    {
        const s = try json.parse(a,
            \\{"type":"object","properties":{"a/b~c":{"type":"array","items":{"type":"object","properties":{"0":{"type":"object","additionalProperties":false}}}}}}
        );
        var v = try json.parse(a, "{\"a/b~c\":[{\"0\":{\"-l\":\"secret\"}}]}");
        try std.testing.expectEqualStrings("An unexpected parameter `a/b~c[0].0.-l` was provided", (try validate(a, s, &v)).?);
    }

    // enum & const of any type (including numbers 1 == 1.0, objects regardless of key order)
    {
        const s = try json.parse(a,
            \\{"type":"object","properties":{"e":{"enum":[1,true,null,{"a":1,"b":2}]},"c":{"const":[1,2]}}}
        );
        var ok1 = try json.parse(a, "{\"e\":{\"b\":2,\"a\":1},\"c\":[1.0,2]}");
        try std.testing.expect(try validateStrict(a, s, ok1) == null);
        var bad1 = try json.parse(a, "{\"e\":false}");
        try std.testing.expect(try validateStrict(a, s, bad1) != null);
        var bad2 = try json.parse(a, "{\"c\":[1,3]}");
        try std.testing.expectEqualStrings("data/c must be equal to constant", (try validateStrict(a, s, bad2)).?);
        _ = &ok1;
        _ = &bad1;
        _ = &bad2;
    }

    // type list, anyOf, oneOf, allOf, not, if/then/else
    {
        const s = try json.parse(a,
            \\{"type":"object","properties":{
            \\"u":{"type":["string","null"]},
            \\"any":{"anyOf":[{"type":"integer"},{"type":"boolean"}]},
            \\"one":{"oneOf":[{"type":"number","minimum":0},{"type":"number","maximum":10}]},
            \\"all":{"allOf":[{"type":"integer","minimum":2},{"type":"integer","maximum":5}]},
            \\"neg":{"not":{"type":"string"}}
            \\},"if":{"properties":{"kind":{"const":"a"}},"required":["kind"]},"then":{"required":["x"]},"else":{"required":["y"]}}
        );
        try std.testing.expect(try validateStrict(a, s, try json.parse(a, "{\"kind\":\"a\",\"x\":1,\"u\":null,\"any\":true,\"one\":20,\"all\":3,\"neg\":42}")) == null);
        try std.testing.expect(try validateStrict(a, s, try json.parse(a, "{\"kind\":\"a\"}")) != null);
        try std.testing.expect(try validateStrict(a, s, try json.parse(a, "{\"kind\":\"b\"}")) != null);
        try std.testing.expect(try validateStrict(a, s, try json.parse(a, "{\"kind\":\"b\",\"y\":1,\"one\":5}")) != null); // matches both branches of oneOf
        try std.testing.expect(try validateStrict(a, s, try json.parse(a, "{\"kind\":\"b\",\"y\":1,\"neg\":\"oops\"}")) != null);
    }

    // coerce-on-failure preserves valid union input and does not commit failed coercion
    {
        const s = try json.parse(a,
            \\{"type":"object","required":["value"],"properties":{"value":{"oneOf":[{"type":"string"},{"type":"number"}]}}}
        );
        var v_num = try json.parse(a, "{\"value\":123}");
        try std.testing.expect(try validateWithMode(a, s, &v_num, .coerce_on_failure) == null);
        try std.testing.expect(json.get(v_num, "value").? == .integer);

        var v_str = try json.parse(a, "{\"value\":\"123\"}");
        try std.testing.expect(try validateWithMode(a, s, &v_str, .coerce_on_failure) == null);
        try std.testing.expect(json.get(v_str, "value").? == .string);

        const s2 = try json.parse(a, "{\"type\":\"object\",\"properties\":{\"offset\":{\"type\":\"number\",\"minimum\":0}}}");
        var v_bad = try json.parse(a, "{\"offset\":\"-1\"}");
        try std.testing.expect(try validateWithMode(a, s2, &v_bad, .coerce_on_failure) != null);
        try std.testing.expect(json.get(v_bad, "offset").? == .string); // original preserved
    }

    // Unicode code-point string length (😀 is 1 code point, 4 UTF-8 bytes, 2 UTF-16 units)
    {
        const s = try json.parse(a, "{\"type\":\"string\",\"minLength\":1,\"maxLength\":1}");
        try std.testing.expect(try validateStrict(a, s, .{ .string = "😀" }) == null);
        try std.testing.expect(try validateStrict(a, s, .{ .string = "😀a" }) != null);
        try std.testing.expect(try validateStrict(a, s, .{ .string = "" }) != null);
    }

    // Recursive $ref with $defs and direct cycle detection
    {
        const tree_s = try json.parse(a,
            \\{"$schema":"https://json-schema.org/draft/2020-12/schema","$defs":{"node":{"type":"object","required":["v"],"properties":{"v":{"type":"integer"},"next":{"$ref":"#/$defs/node"}}}},"$ref":"#/$defs/node"}
        );
        try std.testing.expect(try validateStrict(a, tree_s, try json.parse(a, "{\"v\":1,\"next\":{\"v\":2,\"next\":{\"v\":3}}}")) == null);
        try std.testing.expect(try validateStrict(a, tree_s, try json.parse(a, "{\"v\":1,\"next\":{\"v\":\"bad\"}}")) != null);

        const cycle_s = try json.parse(a, "{\"$ref\":\"#\"}");
        try std.testing.expect(try validateStrict(a, cycle_s, try json.parse(a, "{}")) != null);
    }

    // prefixItems (draft 2020-12), patternProperties, additionalProperties schema, minProperties/maxProperties, exclusive limits, multipleOf
    {
        const s = try json.parse(a,
            \\{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object","minProperties":1,"maxProperties":3,
            \\"properties":{"coords":{"type":"array","prefixItems":[{"type":"number"},{"type":"number"}],"items":false},"n":{"type":"number","exclusiveMinimum":0,"exclusiveMaximum":10,"multipleOf":0.5}},
            \\"patternProperties":{"^x_":{"type":"string","pattern":"^[a-z]+$"}},
            \\"additionalProperties":{"type":"integer"}}
        );
        try std.testing.expect(try validateStrict(a, s, try json.parse(a, "{\"coords\":[1,2],\"x_a\":\"ok\",\"extra\":5}")) == null);
        try std.testing.expect(try validateStrict(a, s, try json.parse(a, "{\"coords\":[1,2,3]}")) != null);
        try std.testing.expect(try validateStrict(a, s, try json.parse(a, "{\"x_a\":\"BAD\"}")) != null);
        try std.testing.expect(try validateStrict(a, s, try json.parse(a, "{\"extra\":\"not-int\"}")) != null);
        try std.testing.expect(try validateStrict(a, s, try json.parse(a, "{\"n\":0}")) != null);
        try std.testing.expect(try validateStrict(a, s, try json.parse(a, "{\"n\":2.5}")) == null);
        try std.testing.expect(try validateStrict(a, s, try json.parse(a, "{\"n\":2.3}")) != null);
        try std.testing.expect(try validateStrict(a, s, try json.parse(a, "{}")) != null);
    }

    // ReDoS pattern terminates cleanly with timeout error
    {
        const evil_s = try json.parse(a, "{\"type\":\"string\",\"pattern\":\"^(a+)+$\"}");
        const err = (try validateStrict(a, evil_s, .{ .string = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa!" })).?;
        try std.testing.expect(std.mem.find(u8, err, "timed out") != null);
    }

    // Unsupported standard validation keywords never pass silently
    {
        const s = try json.parse(a, "{\"type\":\"object\",\"unevaluatedProperties\":false}");
        var v = try json.parse(a, "{}");
        try std.testing.expect(std.mem.find(u8, (try validate(a, s, &v)).?, "unsupported schema keyword") != null);
        try std.testing.expect(std.mem.find(u8, (try validateSchema(a, s)).?, "unsupported schema keyword") != null);
    }

    // validateSchema vs validateAgentSchema
    {
        const num_schema = try json.parse(a, "{\"type\":\"number\"}");
        try std.testing.expect(try validateSchema(a, num_schema) == null);
        try std.testing.expect(try validateAgentSchema(a, num_schema) != null);

        const ghost_req = try json.parse(a, "{\"type\":\"object\",\"properties\":{},\"required\":[\"missing\"]}");
        try std.testing.expect(try validateSchema(a, ghost_req) == null);
        try std.testing.expect(std.mem.find(u8, (try validateAgentSchema(a, ghost_req)).?, "not defined in properties") != null);

        const bad_meta = try json.parse(a, "{\"type\":\"bogus\"}");
        try std.testing.expect(try validateSchema(a, bad_meta) != null);

        const good_agent = try json.parse(a, "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\"}},\"required\":[\"a\"]}");
        try std.testing.expect(try validateAgentSchema(a, good_agent) == null);

        // Conditional combinator `then.required` referencing enclosing object's `properties` is valid.
        const cond_agent = try json.parse(a,
            \\{"type":"object","properties":{"kind":{"type":"string"},"x":{"type":"string"}},"if":{"properties":{"kind":{"const":"a"}},"required":["kind"]},"then":{"required":["x"]}}
        );
        try std.testing.expect(try validateAgentSchema(a, cond_agent) == null);

        // Unsatisfiable exclusive bounds are rejected by validateAgentSchema.
        const bad_excl = try json.parse(a, "{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"number\",\"exclusiveMinimum\":5,\"maximum\":5}}}");
        try std.testing.expect(try validateAgentSchema(a, bad_excl) != null);
    }

    // Integral float 2.0 normalizes to .integer in coerce mode, and large integral string "1e16" coerces to integer.
    {
        const s = try json.parse(a, "{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"integer\"},\"big\":{\"type\":\"integer\"}}}");
        var v = try json.parse(a, "{\"n\":2.0,\"big\":\"1e16\"}");
        try std.testing.expect(try validate(a, s, &v) == null);
        try std.testing.expect(json.get(v, "n").? == .integer);
        try std.testing.expectEqual(@as(i64, 2), json.get(v, "n").?.integer);
    }

    // Unused broken $ref in $defs does not disable validation of active properties.
    {
        const s = try json.parse(a, "{\"$defs\":{\"unused\":{\"$ref\":\"#/$defs/missing\"}},\"type\":\"object\",\"required\":[\"x\"]}");
        var v = try json.parse(a, "{}");
        try std.testing.expectEqualStrings("params must have required property 'x'", (try validate(a, s, &v)).?);
    }

    // Draft-07 empty tuple `items: []` is rejected by validateSchema.
    {
        const s = try json.parse(a, "{\"items\":[]}");
        try std.testing.expect(try validateSchema(a, s) != null);
    }
}

test "fuzz schema" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, s: *std.testing.Smith) anyerror!void {
            var buf: [512]u8 = undefined;
            const text = buf[0..s.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const cut = std.mem.findScalar(u8, text, 0) orelse text.len / 2;
            const schema = json.parseOrNull(a, text[0..cut]) orelse return;
            var v = json.parseOrNull(a, text[cut..]) orelse return;
            _ = try validate(a, schema, &v);
        }
    }.run, .{ .corpus = &.{"{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"integer\"}}}\x00{\"a\":\"1\"}"} });
}

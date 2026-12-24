//! Request-level recovery when a model provider rejects specific history blocks
//! with HTTP 400/413 before producing output. Currently handles refused images
//! (I1) and is structured so thinking-signature recovery (N3) plugs into the
//! same State / Attempted / Action / match lifecycle.

const std = @import("std");
const ids = @import("../base/ids.zig");
const util = @import("../base/util.zig");
const types = @import("../model/types.zig");
const history = @import("../model/history.zig");
const Allocator = std.mem.Allocator;

pub const omitted_image_placeholder = "[Image omitted: the model provider rejected image content in this conversation, so earlier images were omitted to continue the session.]";

/// Persisted and in-memory recovery watermarks for a Scope / SessionLog.
pub const State = struct {
    /// Entries up through this UUID have inline images replaced with
    /// `omitted_image_placeholder`.
    strip_images_through: ?ids.Uuid = null,
};

/// Per-request-step guard so each recovery mechanism retries at most once per
/// request step (reset after a request succeeds and advances the turn).
pub const Attempted = struct {
    strip_images: bool = false,
};

/// One pending recovery action to try before committing to `State`.
pub const Action = union(enum) {
    strip_images: struct {
        through: ids.Uuid,
        reason: []const u8,
    },
};

/// Applies a pending (uncommitted) recovery action on top of `base` for the
/// retry request.
pub fn merge(base: State, pending: ?Action) State {
    var out = base;
    if (pending) |p| switch (p) {
        .strip_images => |x| out.strip_images_through = x.through,
    };
    return out;
}

/// Applies the active recovery projections for a message that falls within a
/// stripped range.
pub fn applyToMessage(a: Allocator, m: types.Message, strip_images: bool) Allocator.Error!types.Message {
    if (strip_images) return history.stripMessageImages(a, m, omitted_image_placeholder);
    return m;
}

/// Decides whether a failed request (with no output delivered yet) should be
/// retried with a recovery projection.
pub fn match(
    attempted: *Attempted,
    sel: types.Selection,
    req: *const types.Request,
    tip: ?ids.Uuid,
    e: types.ModelError,
) ?Action {
    if (e.partial != null) return null;
    if (!attempted.strip_images and sel.model.vision and history.hasImages(req.messages)) {
        if (tip) |through| if (isImageRefusalError(e)) {
            attempted.strip_images = true;
            return .{ .strip_images = .{
                .through = through,
                .reason = summaryReason(e),
            } };
        };
    }
    return null;
}

pub fn userWarning(a: Allocator, reason: []const u8) Allocator.Error![]const u8 {
    if (reason.len > 0) {
        return std.fmt.allocPrint(
            a,
            "Warning: the model provider rejected image content ({s}); earlier images were omitted and the request was retried so the session can continue.",
            .{reason},
        );
    }
    return a.dupe(
        u8,
        "Warning: the model provider rejected image content; earlier images were omitted and the request was retried so the session can continue.",
    );
}

pub fn resumedWarning() []const u8 {
    return "Warning: earlier images in this session were omitted after the provider rejected image content.";
}

fn summaryReason(e: types.ModelError) []const u8 {
    const raw = util.trimSpace(e.detail orelse e.provider_message orelse "");
    if (raw.len > 0) return util.cutUtf8(raw, 200);
    if (e.status) |s| if (s == 413) return "HTTP 413";
    return util.cutUtf8(util.trimSpace(e.message), 200);
}

// ---- error classification ---------------------------------------------------

const context_length_codes = [_][]const u8{
    "context_length_exceeded",
    "context_window_exceeded",
    "model_context_window_exceeded",
};

/// QC's `MEDIA_TOO_LARGE_MESSAGE_FRAGMENTS` (image/media subset from
/// `compression-v2/ptl-retry.ts`) plus provider-specific image refusal messages
/// across Anthropic Messages, OpenAI Chat Completions, OpenAI Responses,
/// Gemini, and DashScope/Bailian.
const direct_image_fragments = [_][]const u8{
    // QC ptl-retry.ts MEDIA_TOO_LARGE_MESSAGE_FRAGMENTS (image/media subset)
    "media_too_large",
    "request_too_large",
    "image_block",
    "media_budget",
    "too much media",
    "image(s) exceed api size limit",
    "image was too large",
    "request too large (",
    "too many images",
    // Anthropic / OpenAI / Responses / Gemini / Bailian image errors
    "could not process image",
    "unable to process input image",
    "unable to process image",
    "invalid image",
    "unsupported image",
    "corrupt image",
    "malformed image",
    "broken image",
    "not a valid image",
    "does not represent a valid image",
    "image is not valid",
    "image decoding",
    "decode image",
    "failed to decode image",
    "image_url",
    "input_image",
    "image.source",
    "image_base64",
    "image does not match",
    "image exceeds",
    "image dimensions",
    "image resolution",
    "image size",
    "image format",
    "image is too",
    "image too",
    "image width",
    "image height",
    "aspect ratio",
    "inline_data",
    "inlinedata",
    "multimodal",
};

const image_qualifiers = [_][]const u8{
    "not support",
    "unsupported",
    "invalid",
    "failed",
    "unable",
    "error",
    "exceed",
    "too large",
    "too small",
    "too big",
    "too many",
    "corrupt",
    "decode",
    "download",
    "base64",
    "pixel",
    "dimension",
    "format",
    "mismatch",
    "does not match",
    "reject",
};

const mime_qualifiers = [_][]const u8{
    "image",
    "unsupported",
    "invalid",
    "mismatch",
    "does not match",
};

const vision_qualifiers = [_][]const u8{
    "not support",
    "unsupported",
    "does not",
    "disabled",
};

const base64_qualifiers = [_][]const u8{
    "invalid",
    "decode",
    "malformed",
    "corrupt",
};

fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |n| if (std.ascii.findIgnoreCase(haystack, n) != null) return true;
    return false;
}

fn isThinkingError(text: []const u8) bool {
    return std.ascii.findIgnoreCase(text, "thinking block") != null or
        std.ascii.findIgnoreCase(text, "redacted_thinking") != null or
        std.ascii.findIgnoreCase(text, "invalid signature in thinking") != null;
}

/// Whether `e` is an HTTP 413 or an HTTP 400 / stream `invalid_request` error
/// that may be caused by image content in the request.
pub fn isImageRefusalError(e: types.ModelError) bool {
    // HTTP 413 (Payload Too Large) may be caused by image payload size.
    if (e.status) |s| if (s == 413) return true;

    // Only HTTP 400 or stream-level invalid_request errors qualify.
    const status_ok = if (e.status) |s| s == 400 else e.kind == .invalid_request;
    if (!status_ok) return false;
    if (e.kind != .invalid_request and e.kind != .prompt_too_long) return false;

    // Pure token context-window overflow belongs to compaction, not image stripping.
    if (e.code) |code| {
        for (context_length_codes) |c_code| {
            if (std.ascii.eqlIgnoreCase(code, c_code)) return false;
        }
        if (containsAny(code, &.{ "media_too_large", "request_too_large", "invalid_image", "image_too_large" })) {
            return true;
        }
    }

    // Inspect OpenAI-style `error.param` (e.g. `"input_image"`, `"image_url"`).
    if (e.error_param) |param| {
        if (containsAny(param, &.{ "image", "inline_data", "inlinedata", "media_type", "mime_type" })) {
            return true;
        }
    }

    // Inspect only parsed structured `detail` (never `provider_message`, which
    // falls back to raw HTTP bodies when a JSON error has no `message`).
    const text = util.trimSpace(e.detail orelse "");
    if (text.len == 0) return false;

    // Leave thinking-signature rejections for N3.
    if (isThinkingError(text)) return false;

    if (containsAny(text, &direct_image_fragments)) return true;

    if (std.ascii.findIgnoreCase(text, "image") != null and containsAny(text, &image_qualifiers)) return true;
    if (containsAny(text, &.{ "media_type", "mime_type", "mimetype", "mime type" }) and containsAny(text, &mime_qualifiers)) return true;
    if (std.ascii.findIgnoreCase(text, "vision") != null and containsAny(text, &vision_qualifiers)) return true;
    if (std.ascii.findIgnoreCase(text, "base64") != null and containsAny(text, &base64_qualifiers)) return true;

    return false;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;
const errors = @import("../model/errors.zig");

test "recovery: classifies image 400s and 413 while leaving unrelated 400s alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Positive cases across QC media rules and all four protocols.
    const positive_400s = [_][]const u8{
        "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Could not process image\"}}",
        "{\"error\":{\"code\":\"invalid_request_error\",\"message\":\"messages.0.content.0.image.source.base64: invalid base64 data\"}}",
        "{\"error\":{\"message\":\"Image does not match the provided media type image/png\"}}",
        "{\"error\":{\"message\":\"image exceeds 5 MB maximum: 6000000 bytes > 5242880 bytes\"}}",
        "{\"error\":{\"message\":\"You uploaded an unsupported image. Please make sure your image is below 20 MB.\"}}",
        "{\"error\":{\"message\":\"Invalid value for 'input_image': bad url\"}}",
        "{\"error\":{\"message\":\"Invalid image_url format\"}}",
        "{\"error\":{\"message\":\"This model does not support vision inputs\"}}",
        "{\"error\":{\"message\":\"Unable to process input image\"}}",
        "{\"error\":{\"message\":\"Request contains an invalid argument: inlineData\"}}",
        "{\"error\":{\"message\":\"Failed to download multimodal content\"}}",
        "{\"error\":{\"code\":\"media_too_large\",\"message\":\"Request exceeds limit\"}}",
        "{\"error\":{\"message\":\"Image(s) exceed API size limit\"}}",
        "{\"error\":{\"message\":\"Too many images in request\"}}",
        "{\"error\":{\"message\":\"Unsupported MIME type: image/webp\"}}",
        "{\"error\":{\"message\":\"image resolution is too small\"}}",
        // Gemini streamGenerateContent HTTP 400 wrapped in a JSON array.
        "[{\"error\":{\"code\":400,\"message\":\"Unable to process input image.\",\"status\":\"INVALID_ARGUMENT\"}}]",
        // OpenAI error identifying the image field via `error.param`.
        "{\"error\":{\"type\":\"invalid_request_error\",\"param\":\"input_image\",\"message\":\"Invalid value\"}}",
        "Invalid image data",
    };
    for (positive_400s) |body| {
        const e = try errors.describe(a, .{ .http = .{ .operation = "op", .status = 400, .body = body } }, "");
        try testing.expect(isImageRefusalError(e));
    }

    // HTTP 413 always qualifies when images were sent.
    const e413 = try errors.describe(a, .{ .http = .{ .operation = "op", .status = 413, .body = "{\"error\":{\"message\":\"Request Entity Too Large\"}}" } }, "");
    try testing.expect(isImageRefusalError(e413));

    // Gemini stream 400 error carries status=400 and qualifies.
    const gemini_stream = try errors.describe(a, .{ .stream = .{ .message = "Unable to process input image", .status = 400 } }, "");
    try testing.expectEqual(@as(?u16, 400), gemini_stream.status);
    try testing.expect(isImageRefusalError(gemini_stream));

    // Anthropic stream invalid_request_error without HTTP status qualifies.
    const anthropic_stream = try errors.describe(a, .{ .stream = .{
        .message = "Could not process image",
        .code = "invalid_request_error",
    } }, "");
    try testing.expect(isImageRefusalError(anthropic_stream));

    // Negative cases: unrelated 400s, context overflow, thinking signatures, non-400 statuses.
    const negative_400s = [_][]const u8{
        "{\"error\":{\"message\":\"Invalid parameter: temperature must be between 0 and 2\"}}",
        "{\"error\":{\"message\":\"Tool 'foo' has invalid JSON schema\"}}",
        "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"This model's maximum context length is 128000 tokens\"}}",
        "{\"error\":{\"code\":\"context_window_exceeded\",\"message\":\"Input exceeds context window\"}}",
        "{\"error\":{\"message\":\"messages.2.content.0: Invalid signature in thinking block\"}}",
        "{\"error\":{\"message\":\"Invalid data in redacted_thinking block\"}}",
        "{\"error\":{\"message\":\"Bad Request\"}}",
        "{\"error\":{\"message\":\"max_tokens: must be >= 1\"}}",
        // Echoed user text in a debug field outside `error.message` must not trigger recovery,
        // including when `error.message` is omitted completely.
        "{\"error\":{\"message\":\"Bad parameter\"},\"debug_echo\":\"could not process image\"}",
        "{\"error\":{\"reason\":\"bad_param\"},\"debug_echo\":\"could not process image\"}",
    };
    for (negative_400s) |body| {
        const e = try errors.describe(a, .{ .http = .{ .operation = "op", .status = 400, .body = body } }, "");
        try testing.expect(!isImageRefusalError(e));
    }

    // Non-400/413 HTTP errors (401, 403, 404, 429, 500) never trigger image stripping.
    for ([_]u16{ 401, 403, 404, 429, 500, 502 }) |status| {
        const e = try errors.describe(a, .{ .http = .{ .operation = "op", .status = status, .body = "{\"error\":{\"message\":\"Could not process image\"}}" } }, "");
        try testing.expect(!isImageRefusalError(e));
    }
}

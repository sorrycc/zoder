//! Library module: re-exports every module and collects their tests.

/// Printed by `--version`; the SDK compares it with its minimum.
pub const version = @import("build_options").version;

pub const json = @import("base/json.zig");
pub const util = @import("base/util.zig");
pub const platform = @import("base/platform.zig");
pub const regex = @import("base/regex.zig");
pub const glob = @import("base/glob.zig");
pub const diff = @import("base/diff.zig");
pub const frontmatter = @import("base/frontmatter.zig");
pub const jsonc = @import("base/jsonc.zig");
pub const ids = @import("base/ids.zig");
pub const paths = @import("config/paths.zig");
pub const env = @import("config/env.zig");
pub const settings = @import("config/settings.zig");
pub const providers = @import("config/providers.zig");
pub const Cancel = @import("runtime/Cancel.zig");
pub const Runtime = @import("runtime/Runtime.zig");
pub const registry = @import("runtime/registry.zig");
pub const contracts = @import("runtime/contracts.zig");
pub const Scope = @import("runtime/Scope.zig");
pub const types = @import("model/types.zig");
pub const select = @import("model/select.zig");
pub const sse = @import("model/sse.zig");
pub const errors = @import("model/errors.zig");
pub const retry = @import("model/retry.zig");
pub const Aggregator = @import("model/Aggregator.zig");
pub const history = @import("model/history.zig");
pub const wire_chat = @import("model/wire/chat.zig");
pub const wire_messages = @import("model/wire/messages.zig");
pub const wire_responses = @import("model/wire/responses.zig");
pub const wire_gemini = @import("model/wire/gemini.zig");
pub const wire = @import("model/wire.zig");
pub const transport = @import("model/transport.zig");
pub const EventStream = @import("model/EventStream.zig");
pub const custom = @import("model/custom.zig");
pub const fake = @import("model/fake.zig");
pub const Turn = @import("runtime/Turn.zig");
pub const HookEngine = @import("hooks/Engine.zig");
pub const tool_registry = @import("tools/Registry.zig");
pub const executor = @import("tools/executor.zig");
pub const stub = @import("tools/stub.zig");
pub const memory = @import("session/memory.zig");
pub const frames = @import("protocol/frames.zig");
pub const Emitter = @import("protocol/Emitter.zig");
pub const git = @import("base/git.zig");
pub const prompt = @import("agent/prompt.zig");
pub const instructions = @import("agent/instructions.zig");
pub const git_context = @import("agent/git_context.zig");
pub const input = @import("cli/input.zig");
pub const headless = @import("cli/headless.zig");
pub const args = @import("cli/args.zig");
pub const exit_code = @import("cli/exit_code.zig");
pub const mcp_command = @import("cli/mcp_command.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("imports_test.zig");
    _ = @import("turn_test.zig");
}

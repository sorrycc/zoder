//! Re-exports the registry, whose code is in `runtime/registry.zig`.

const c = @import("../runtime/contracts.zig");

pub const Registry = c.Registry;
pub const ToolView = c.ToolView;
pub const ViewFilter = c.ViewFilter;

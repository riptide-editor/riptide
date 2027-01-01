//! RIPTIDE's library: what is specific to RIPTIDE or to its debugger, and
//! the protocols other programs take from RIPTIDE (DAP, LSP), as the module
//! `riptide` that `build.zig` exports. It imports rstd and nothing of the
//! program's (`docs/design.md`, "RIPTIDE's library").

pub const artifact = @import("artifact/__root__.zig");
pub const dap = @import("dap/__root__.zig");
pub const debug = @import("debug/__root__.zig");
pub const lsp = @import("lsp/__root__.zig");
pub const windows = @import("_os/windows/__root__.zig");

test {
    _ = artifact;
    _ = dap;
    _ = debug;
    _ = lsp;
    _ = windows;
}

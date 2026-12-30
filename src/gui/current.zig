//! The interface the window talks to: its table, linked in, or in the split
//! build (`-Dhot-reload`, #785) the one of the DLL loaded last (`live.zig`).

const line = @import("table.zig");

pub const hot_reload = @import("build_options").hot_reload;
/// Whether a message can make the GPU fail, for checks (`-Dgpu-faults`, #992).
pub const gpu_faults = @import("build_options").gpu_faults;

/// Set anew only between two messages of the window's own loop, when no
/// function of the interface is running.
pub var table: *const line.Table = if (hot_reload) undefined else &@import("Interface.zig").table;

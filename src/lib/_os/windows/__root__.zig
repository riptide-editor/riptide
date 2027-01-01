//! The library's Windows code: the debug adapter on Windows's Debugger
//! Engine, C++ names undecorated, and the paths of the kernel's
//! files. Process control's Windows side (`demon`) is reached through
//! `debug.demon`.

const sysinfo = @import("builtin");

/// `void` elsewhere.
pub const dbgeng = if (sysinfo.target.os.tag == .windows) @import("dbgeng/__root__.zig") else void;
pub const kernel_path = @import("kernel_path.zig");
/// `void` elsewhere.
pub const undecorate = if (sysinfo.target.os.tag == .windows) @import("undecorate.zig") else void;

test {
    _ = dbgeng;
    _ = kernel_path;
    _ = undecorate;
}

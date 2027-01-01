//! The debugger's formats and layers (`docs/design.md`, "The layers").

pub const arch = @import("arch/__root__.zig");
pub const codeview = @import("codeview/__root__.zig");
pub const demon = @import("demon/__root__.zig");
pub const dwarf = @import("dwarf/__root__.zig");
pub const gdbremote = @import("gdbremote/__root__.zig");
pub const itanium = @import("itanium.zig");
pub const kerneldump = @import("kerneldump/__root__.zig");
pub const minidump = @import("minidump/__root__.zig");
pub const pdb = @import("pdb/__root__.zig");
pub const rdi = @import("rdi/__root__.zig");
pub const unwind = @import("unwind/__root__.zig");

test {
    _ = arch;
    _ = codeview;
    _ = demon;
    _ = dwarf;
    _ = gdbremote;
    _ = itanium;
    _ = kerneldump;
    _ = minidump;
    _ = pdb;
    _ = rdi;
    _ = unwind;
}

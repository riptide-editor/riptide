//! Where the image of a dump's module may be on this machine: beside the
//! dump, where the program or the kernel had it, and in the symbol stores.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const info = @import("../../info/__root__.zig");
const Dump = @import("Dump.zig");

const Allocator = std.mem.Allocator;
const path = std.Io.Dir.path;
const kernel_path = riptide.windows.kernel_path;

/// The files to look at for `module`, the first that is its image taken;
/// `path` is `riptide.windows.kernel_path.toProgram`'s.
pub fn images(a: Allocator, dump: *const Dump, module: *const Dump.Module, local: []const u8, folder: []const u8, symbols: ?*info.symbols.Symbols) Allocator.Error![]const []const u8 {
    const name = path.basenameWindows(module.path);
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(a, &.{ try a.print("{s}/{s}", .{ folder, name }), local });
    // a 32-bit program finds its system folder under the other one's name
    const system = path.dirnameWindows(local) orelse "";
    if (dump.programArch() == .x86 and std.ascii.eqlIgnoreCase(path.basenameWindows(system), "system32")) {
        try out.append(a, try a.print("{s}\\SysWOW64\\{s}", .{ path.dirnameWindows(system) orelse "", name }));
    }
    // a small kernel dump has the name alone
    if (dump.isKernel() and path.dirnameWindows(local) == null and name.len != 0) {
        const root = try kernel_path.windowsFolder(a);
        try out.appendSlice(a, &.{ try a.print("{s}\\System32\\{s}", .{ root, name }), try a.print("{s}\\System32\\drivers\\{s}", .{ root, name }) });
    }
    if (symbols) |s| {
        const places = try s.imagePlaces(a, name, module.time_date_stamp, module.range.len());
        try out.appendSlice(a, places.folders);
        if (places.cache.len != 0) try out.append(a, places.cache);
    }
    return out.items;
}

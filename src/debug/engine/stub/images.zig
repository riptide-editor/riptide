//! Where the image of a module on a stub's machine is on this one, for its
//! debug information: a file of the same path here may be another build, so
//! that one is taken only where it is the module's by its time stamp, size
//! and the debug information both name.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const paths = @import("../paths.zig");
const path_maps = @import("../../../project/path_maps.zig");
const Ctrl = @import("../Ctrl.zig");
const Image = @import("../dumps/Image.zig");
const Module = @import("../dumps/Dump.zig").Module;

const Allocator = std.mem.Allocator;
const demon = riptide.debug.demon;
const pe = rstd.pe;

/// More than any linker's headers have.
const header_size = 4096;

/// The image of the module `ev` loads, in `arena`; null for none here: the
/// targets' programs and the files beside them, what the file path `maps`
/// make of the path it has there (#953), that path itself, and the symbol
/// stores.
pub fn find(c: *Ctrl, arena: Allocator, ev: *const demon.Event, maps: []const path_maps.PathMap) Allocator.Error!?[]const u8 {
    const mi = ev.module_info orelse return null;
    var headers: [header_size]u8 = undefined;
    const got = c.read(ev.process, ev.address, &headers);
    const info = pe.BinInfo.init(arena, headers[0..@intCast(got)]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotPe, error.TruncatedHeader, error.UnknownOptionalHeader => return null,
    };
    const module: Module = .{
        .range = .{ .min = ev.address, .max = ev.address +| info.image_size },
        .path = ev.string,
        .time_date_stamp = info.timestamp,
        .checksum = 0,
        .codeview = .{
            .magic = if (std.mem.allEqual(u8, &mi.debug_info_guid, 0)) 0 else pe.format.codeview_pdb70_magic,
            .guid = std.mem.bytesToValue(pe.format.Guid, &mi.debug_info_guid),
        },
    };
    const name = paths.fileName(ev.string);
    var files: std.ArrayList([]const u8) = .empty;
    for (c.machines.stub.images()) |image| {
        // it may have another name there
        try files.append(arena, image);
        try files.append(arena, try arena.print("{s}/{s}", .{ paths.folder(image), name }));
    }
    const mapped = try path_maps.local(arena, maps, ev.string);
    if (!std.mem.eql(u8, mapped, ev.string)) try files.append(arena, mapped);
    if (!paths.isShare(ev.string)) try files.append(arena, ev.string);
    if (c.di.symbols) |*s| {
        const places = try s.imagePlaces(arena, name, module.time_date_stamp, module.range.len());
        try files.appendSlice(arena, places.folders);
        if (places.cache.len != 0) try files.append(arena, places.cache);
    }
    for (files.items) |path| {
        var image = try Image.open(c.gpa, c.io, path, &module) orelse continue;
        image.close(c.gpa, c.io);
        return try paths.normalized(arena, path);
    }
    return null;
}

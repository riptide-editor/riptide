//! riptide dap: a debug adapter on standard input and output, which the
//! window starts as it starts any other (`debug_adapter`, #705). The one
//! there is, `dbgeng`, is on Windows's Debugger Engine; it is rstd's
//! (`riptide.windows.dbgeng.Adapter`).

const std = @import("std");
const sysinfo = @import("builtin");
const rstd = @import("rstd");
const riptide = @import("riptide");

const symbols = @import("info/symbols.zig");

const Allocator = std.mem.Allocator;

pub const usage = "riptide dap dbgeng [--symbols FOLDER]... [--fetch FOLDER URL...]";

/// Serves the client until it is gone. `--symbols` names a folder laid out
/// as a symbol store. `--fetch` names one more, and the symbol servers that
/// a kernel dump's PDBs are fetched into it from. Returns the program's
/// exit code.
pub fn run(gpa: Allocator, arena: Allocator, io: std.Io, args: []const []const u8) !u8 {
    var stores: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i + 1 < args.len and std.mem.eql(u8, args[i], "--symbols")) : (i += 2) try stores.append(arena, args[i + 1]);
    var fetcher: ?symbols.Symbols = null;
    defer if (fetcher) |*f| f.deinit();
    if (i + 2 < args.len and std.mem.eql(u8, args[i], "--fetch")) {
        for (args[i + 2 ..]) |url| if (!symbols.isServer(url)) return refuse(io, "Usage: " ++ usage ++ "\n", 2);
        try stores.append(arena, args[i + 1]);
        fetcher = try .init(gpa, io, args[i + 1]);
        try fetcher.?.set(.{ .path = args[i + 2 ..] });
        i = args.len;
    }
    if (args.len == 0 or !std.mem.eql(u8, args[0], "dbgeng") or i != args.len) return refuse(io, "Usage: " ++ usage ++ "\n", 2);
    if (sysinfo.target.os.tag != .windows) return refuse(io, "riptide dap: Windows's Debugger Engine is on Windows only\n", 1);
    const dbgeng = riptide.windows.dbgeng;
    var c: dbgeng.C = .init(gpa);
    defer c.deinit();
    try dbgeng.Adapter.serve(gpa, io, rstd.io.stdin().handle, rstd.io.stdout().handle, .{
        .name = "RIPTIDE's dbgeng",
        .language = c.language(),
        .symbols = .{ .stores = stores.items, .fetch = if (fetcher) |*f| .{ .ctx = f, .call = &fetch } else null },
    });
    return 0;
}

/// What the engine asks for while it opens a dump or reads a stack, which
/// waits for it.
fn fetch(ctx: *anyopaque, pdb: riptide.windows.dbgeng.Engine.Pdb) void {
    const s: *symbols.Symbols = @ptrCast(@alignCast(ctx));
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    // without it the functions have no names, as where no server has it
    const places = s.places(arena.allocator(), pdb.name, pdb.guid, pdb.age) catch return;
    if (places.download) _ = s.fetch(places.cache, null) catch return;
}

fn refuse(io: std.Io, text: []const u8, code: u8) u8 {
    rstd.io.stderr().writeStreamingAll(io, text) catch {};
    return code;
}

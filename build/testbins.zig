//! The programs the tests read and never run (`test_bins`): rstd's own, of
//! its `test/bins`, and the library's, of `src/lib/debug/_test/bins` and
//! a 32-bit build of rstd's `prog.c`, compiled for x86_64-windows or x86.
//! LLD writes a PDB beside each.

// cspell:ignore gsplit nostdinc

const std = @import("std");
const rstd = @import("rstd");

const CompileCommands = @import("compile_commands.zig");

const testbins = rstd.buildroot.testbins;
const Bin = testbins.Bin;
const Build = std.Build;

/// Those of rstd's `test/bins` that rstd itself does not build.
const rstd_sources = [_]Bin{
    .{ .name = "prog_c_x86", .src = "prog.c", .kind = .exe, .ext = "exe", .arch = .x86 },
};

/// Those of `src/lib/debug/_test/bins`.
const own = [_]Bin{
    .{ .name = "dwarf4_c", .src = "dwarf.c", .kind = .exe, .ext = "exe", .dwarf = 4 },
    .{ .name = "dwarf5_c", .src = "dwarf.c", .kind = .exe, .ext = "exe", .dwarf = 5 },
    .{ .name = "dwarf5_opt_c", .src = "dwarf.c", .kind = .exe, .ext = "exe", .dwarf = 5, .optimize = .fast },
    .{ .name = "dwarf4_c_x86", .src = "dwarf.c", .kind = .exe, .ext = "exe", .dwarf = 4, .arch = .x86 },
    .{ .name = "dwarf5_opt_c_x86", .src = "dwarf.c", .kind = .exe, .ext = "exe", .dwarf = 5, .optimize = .fast, .arch = .x86 },
    .{ .name = "dwarf5_cpp", .src = "dwarf.cpp", .kind = .exe, .ext = "exe", .dwarf = 5 },
};

const own_dir = "src/lib/debug/_test/bins";

/// `dwarf.c`, optimized, twice for each DWARF version: `split<v>` with what
/// `-gsplit-dwarf` leaves in the image and `split<v>_dwo` with the rest, and
/// `whole<v>`, the same code with all of it in the image. Through `zig clang`,
/// since a compile step keeps no `.dwo` file, and `zig cc` finds the object
/// alone in its cache where another build folder made it.
const split_versions = [_]u8{ 4, 5 };

fn addSplit(b: *Build, wf: *Build.Step.WriteFile, src: *std.ArrayList(u8), version: u8, split: bool) !void {
    const name = b.fmt("{s}{d}", .{ if (split) "split" else "whole", version });
    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "clang", "-target", "x86_64-windows-gnu", "-std=c11", "-O2", b.fmt("-gdwarf-{d}", .{version}), "-nostdinc", "-D_UCRT" });
    for ([_][]const u8{ "include", "libc/include/any-windows-any" }) |dir| {
        cc.addArg("-isystem");
        cc.addDirectoryArg(.{ .relative = .{ .base = .zig_lib, .sub_path = dir } });
    }
    if (split) {
        cc.addArgs(&.{ "-gsplit-dwarf", "-Xclang", "-split-dwarf-output", "-Xclang" });
        _ = wf.addCopyFile(cc.addOutputFileArg(b.fmt("{s}.dwo", .{name})), b.fmt("{s}.dwo", .{name}));
        try src.print(b.allocator, "pub const {s}_dwo = @embedFile(\"{s}.dwo\");\n", .{ name, name });
    }
    cc.addArg("-c");
    cc.addFileArg(b.path(own_dir ++ "/dwarf.c"));
    cc.addArg("-o");
    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu });
    const mod = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .debug, .link_libc = true });
    mod.addObjectFile(cc.addOutputFileArg(b.fmt("{s}.o", .{name})));
    const exe = b.addExecutable(.{ .name = name, .root_module = mod, .use_llvm = true, .use_lld = true });
    _ = wf.addCopyFile(exe.getEmittedBin(), b.fmt("{s}.exe", .{name}));
    try src.print(b.allocator, "pub const {s}_image = @embedFile(\"{s}.exe\");\n", .{ name, name });
}

/// `test_bins`: for each program `<name>_image`, `<name>_pdb` (but for one
/// with DWARF) and `<name>_src`, its bytes; then `addSplit`'s. rstd's own
/// come through rstd's module, `rstd_test_bins`.
pub fn module(b: *Build, rstd_builder: *Build, commands: CompileCommands) !*Build.Module {
    const wf = b.addWriteFiles();
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(b.allocator, "//! The tests' programs (build/testbins.zig).\n\nconst rstd_bins = @import(\"rstd_test_bins\");\n\n");
    for (testbins.bins) |bin| {
        try src.print(b.allocator, "pub const {s}_image = rstd_bins.{s}_image;\n", .{ bin.name, bin.name });
        if (bin.dwarf == null) try src.print(b.allocator, "pub const {s}_pdb = rstd_bins.{s}_pdb;\n", .{ bin.name, bin.name });
        try src.print(b.allocator, "pub const {s}_src = rstd_bins.{s}_src;\n", .{ bin.name, bin.name });
    }
    try testbins.addBins(b, wf, &src, rstd_builder.path("test/bins"), &rstd_sources);
    try testbins.addBins(b, wf, &src, b.path(own_dir), &own);
    for (split_versions) |v| {
        for ([_]bool{ true, false }) |split| try addSplit(b, wf, &src, v, split);
    }
    commands.add(.{ .files = &.{b.path(own_dir ++ "/dwarf.c")}, .flags = &.{"-std=c11"} });
    commands.add(.{ .files = &.{b.path(own_dir ++ "/dwarf.cpp")}, .flags = &.{ "-std=c++17", "-fno-exceptions", "-fno-rtti" } });
    const m = b.createModule(.{ .root_source_file = wf.add("test_bins.zig", src.items) });
    m.addImport("rstd_test_bins", try testbins.module(rstd_builder));
    return m;
}

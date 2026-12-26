//! Tests: `debug_adapter: "dbgeng"`, RIPTIDE's own adapter on Windows's
//! Debugger Engine (#705), as `riptide dap dbgeng` with real console
//! programs: one of 64 and one of 32 bits stopped at a breakpoint, their
//! locals, a step and the end, and a crash dump opened, then by RIPTIDE's
//! own engine; a kernel dump (#795).

const std = @import("std");
const build_options = @import("build_options");
const eval = @import("../../../debug/eval/__root__.zig");
const engine_harness = @import("../../../debug/engine/_test/harness.zig");
const kernel_dump = @import("../../../debug/engine/_test/kernel_dump.zig");
const crash_dump = @import("../../../debug/engine/_test/crash_dump.zig");
const dap_test = @import("dap.zig");
const dbg_test = @import("debugger.zig");
const frame_test = @import("../../_test/frame.zig");
const Session = @import("Session.zig");
const symbol_server = @import("../../../debug/info/_test/fake_symbol_server.zig");
const Settings = @import("../../../project/Settings.zig");
const watch_rows = @import("../watch/text_rows.zig");

const testing = std.testing;
const Io = std.Io;
const Fixture = frame_test.Fixture;

fn absolute(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    const full = try Io.Dir.path.resolveAlloc(a, &.{ try std.process.currentPathAlloc(testing.io, a), path });
    std.mem.replaceScalar(u8, full, '\\', '/');
    return full;
}

fn local(f: *Fixture, a: std.mem.Allocator, name: []const u8, want: []const u8) !void {
    var view: eval.viz.View = .init(testing.allocator);
    defer view.deinit();
    const rows = try dap_test.rowsWhen(f, a, &view, "query:locals", name, want);
    const r = watch_rows.find(rows, name) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(want, r.value);
}

fn debugged(exe: []const u8) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.frame.io = testing.io;
    f.frame.debugger.dap.own.exe = try absolute(a, build_options.own_dap_exe);
    const line = try engine_harness.markedLine(build_options.debuggee_c_src, "inner_body");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = Settings.file_name, .data = try a.print("debug_adapter: \"dbgeng\"\ntarget: {{ executable: \"{s}\", enabled: 1 }}\nbreakpoint: {{ source_location: \"{s}:{d}\" }}\n", .{ try absolute(a, exe), try absolute(a, build_options.debuggee_c_src), line }) });
    try f.frame.queue.push("open_project", .{ .string = try a.print(".zig-cache/tmp/{s}", .{tmp.sub_path}) });
    try f.step();
    try f.frame.queue.push("run", .{});
    try dap_test.atLine(&f, line);
    const d = &f.frame.debugger;
    try testing.expectEqualStrings(try a.print("Stopped at a breakpoint at debuggee.c:{d}", .{line}), f.frame.status);
    try testing.expectEqualStrings("deb_inner", d.stack.rows[0].place.procedure);
    try testing.expectEqualStrings("main", d.stack.rows[3].place.procedure);
    try local(&f, a, "v", "3");
    try f.frame.queue.push("step_over", .{});
    try dap_test.atLine(&f, line + 1);
    try local(&f, a, "r", "11");
    try f.frame.queue.push("run", .{});
    try dap_test.stepUntil(&f, dap_test.ended);
    try testing.expectEqualStrings("The program exited with code 13", f.frame.status);
}

test "ide debugger: on Windows's Debugger Engine, a program of 64 bits" {
    try debugged(build_options.debuggee_c_exe);
}

test "ide debugger: on Windows's Debugger Engine, a program of 32 bits" {
    try debugged(build_options.debuggee_x86_exe);
}

test "ide debugger: on Windows's Debugger Engine, a crash dump" {
    var s: Session = undefined;
    try s.init(engine_harness.c_program, "inner_body");
    defer s.deinit();
    const f = &s.f;
    const fr = &f.frame;
    const a = s.arena.allocator();
    try s.stepUntil(dbg_test.stackFound);
    const live = fr.debugger.stopped orelse return error.TestUnexpectedResult;
    const path = try a.print(".zig-cache/tmp/{s}/program.dmp", .{s.tmp.sub_path});
    {
        const file = try s.tmp.dir.createFile(testing.io, "program.dmp", .{});
        defer file.close(testing.io);
        const e = &(fr.debugger.engine orelse return error.TestUnexpectedResult);
        try e.ctrl.machines.writeDump(live.process, file.handle, .{ .thread = live.thread, .exception = .{ .code = 0xc0000094, .address = live.vaddr } });
    }
    try s.kill();
    try s.stepUntil(dap_test.ended);

    const p = if (fr.projects.current) |*p| p else return error.TestUnexpectedResult;
    p.settings.gpa.free(p.settings.debug_adapter);
    p.settings.debug_adapter = "";
    p.settings.debug_adapter = try p.settings.gpa.dupe(u8, "dbgeng");
    fr.debugger.dap.own.exe = try absolute(a, build_options.own_dap_exe);
    try fr.queue.push("open", .{ .string = path });
    try dap_test.atLine(f, s.line);
    try testing.expect(fr.debugger.dap.session != null);
    try testing.expectEqualStrings("deb_inner", fr.debugger.stack.rows[0].place.procedure);
    try local(f, a, "v", "3");
    // it does not run, and stays as it is
    try fr.queue.push("run", .{});
    try f.step();
    try dap_test.atLine(f, s.line);
    try fr.queue.push("kill_all", .{});
    try dap_test.stepUntil(f, dap_test.ended);
    // the second choice
    try fr.queue.push("open_crash_dump_in_engine", .{ .string = path });
    try dap_test.atLine(f, s.line);
    try testing.expect(fr.debugger.dap.session == null and fr.debugger.onDump());
    try fr.queue.push("kill_all", .{});
    try dap_test.stepUntil(f, dap_test.ended);
}

fn hasStack(f: *const Fixture) bool {
    return f.frame.debugger.stack.rows.len != 0;
}

test "ide debugger: on Windows's Debugger Engine, a kernel dump, its PDB fetched" {
    var h: engine_harness.Harness = undefined;
    try h.init();
    defer h.deinit();
    const a = h.arena();
    const live = try kernel_dump.stopLive(&h);
    var w = try kernel_dump.machineOf(&h, &live, "\\??\\C:\\riptide_nowhere\\made_up.sys", true);
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "kernel.dmp", .data = try w.finish(.bitmap) });
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = Settings.file_name, .data = "debug_adapter: \"dbgeng\"\n" });
    try crash_dump.killAll(&h);
    const exe = build_options.debuggee_c_exe;
    const pdb = try a.print("{s}.pdb", .{exe[0 .. exe.len - ".exe".len]});
    const name = Io.Dir.path.basename(pdb);
    var server: symbol_server.Server = undefined;
    try server.start(try a.print("/s/{s}/*/{s}", .{ name, name }), try Io.Dir.cwd().readFileAlloc(testing.io, pdb, a, .limited(64 << 20)));
    defer server.deinit();
    const folder = try a.print(".zig-cache/tmp/{s}", .{h.tmp.sub_path});

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.frame.io = testing.io;
    const d = &f.frame.debugger;
    d.dap.own = .{ .exe = try absolute(a, build_options.own_dap_exe), .symbols_dir = try absolute(a, try a.print("{s}/symbols", .{folder})) };
    f.frame.symbols.value.path = &.{try server.url(a, "s")};
    try f.frame.queue.push("open_project", .{ .string = folder });
    try f.step();
    // nothing is asked for with downloads off
    for ([_]bool{ false, true }) |download| {
        f.frame.symbols.value.download = download;
        try f.frame.queue.push("open", .{ .string = try a.print("{s}/kernel.dmp", .{folder}) });
        if (download) {
            try dap_test.atLine(&f, try engine_harness.markedLine(build_options.debuggee_c_src, "inner_body"));
            try testing.expectEqualStrings("deb_inner", d.stack.rows[0].place.procedure);
            try local(&f, a, "v", "3");
        } else {
            try dap_test.stepUntil(&f, hasStack);
            try testing.expect(!std.mem.eql(u8, "deb_inner", d.stack.rows[0].place.procedure));
        }
        try testing.expect(d.dap.session != null);
        try testing.expectEqual(@intFromBool(download), server.count());
        try testing.expect(std.mem.find(u8, f.frame.status, "Bug check 0xd1 (DRIVER_IRQL_NOT_LESS_OR_EQUAL) with 0xffffa00000000008, 0x2, 0x0, ") != null);
        try f.frame.queue.push("kill_all", .{});
        try dap_test.stepUntil(&f, dap_test.ended);
    }
}

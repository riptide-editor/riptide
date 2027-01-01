//! The next demon event for the control thread, running the debuggees for
//! more when none is queued, and the engine events each one makes. Ported
//! from the RAD Debugger's `dbg_engine/dbg_engine_ctrl.c`
//! (`d_ctrl_thread__next_dmn_event`) at d33d0a49 (MIT; Epic Games Tools),
//! for the local demon only: no servers, no spoofs and no ASan special
//! case. A first-chance exception goes back to the program unless its
//! code's filter is on (`exception_codes.zig`).

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const embedded = @import("embedded.zig");
const exception_codes = @import("exception_codes.zig");
const types = @import("types.zig");
const elf_names = @import("remote/elf_names.zig");
const export_names = @import("export_names.zig");
const paths = @import("paths.zig");
const pdb_match = @import("dumps/pdb_match.zig");
const stub_images = @import("stub/images.zig");
const Ctrl = @import("Ctrl.zig");
const info = @import("../info/__root__.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const demon = riptide.debug.demon;
const Event = types.Event;
const Msg = types.Msg;

/// `d_ctrl_thread__next_dmn_event`: the next unfiltered event, copied to
/// `arena`; an error event of kind `not_attached` when nothing runs.
pub fn next(c: *Ctrl, arena: Allocator, msg: *const Msg, ctrls: *demon.RunCtrls) Allocator.Error!demon.Event {
    var scratch_state = std.heap.ArenaAllocator.init(c.gpa);
    defer scratch_state.deinit();
    var ev: demon.Event = while (true) {
        // the queued events first, skipping the first-chance exceptions not asked for
        if (c.dmn_head < c.dmn_events.items.len) {
            const e = c.dmn_events.items[c.dmn_head];
            c.dmn_head += 1;
            const filter = e.kind == .exception and !e.exception_repeated and !exception_codes.stops(msg.exception_filters, e.code);
            ctrls.ignore_previous_exception = !filter;
            const got = if (filter) null else try e.clone(arena);
            if (c.dmn_head >= c.dmn_events.items.len) clearQueue(c);
            if (got) |g| break g;
            continue;
        }

        // none queued: run for more, if anything is to run
        var new_events = false;
        if (c.launch_or_attach_counter > 0 or c.process_counter > 0) {
            _ = scratch_state.reset(.retain_capacity);
            // each in its place among what the program writes to its pipe
            ctrls.debug_strings_apart = c.launcher.output.reading();
            var now = ctrls.*;
            if (c.exception_goes) |goes| {
                now.ignore_previous_exception = !goes;
                now.give_last_chance = goes;
            }
            c.exception_goes = null;
            const evs = try c.machines.run(scratch_state.allocator(), now);
            try c.dmn_events.ensureUnusedCapacity(c.gpa, evs.len);
            for (evs) |e| c.dmn_events.appendAssumeCapacity(try e.clone(c.dmn_arena.allocator()));
            new_events = evs.len != 0;
            c.bumpGens();
        }
        if (!new_events) break .{ .kind = .@"error", .error_kind = .not_attached };
    };
    // its entity goes with the event
    if (ev.kind == .unload_module) if (c.store.fromHandle(ev.module)) |m| {
        ev.string = try arena.dupe(u8, m.string);
    };
    try translate(c, arena, msg, ev);
    return ev;
}

fn clearQueue(c: *Ctrl) void {
    c.dmn_events.clearRetainingCapacity();
    c.dmn_head = 0;
    _ = c.dmn_arena.reset(.retain_capacity);
}

/// The engine events of one demon event, pushed to the interface.
fn translate(c: *Ctrl, arena: Allocator, msg: *const Msg, ev: demon.Event) Allocator.Error!void {
    var out: std.ArrayList(Event) = .empty;
    switch (ev.kind) {
        .create_process => {
            // the launch message this process came from, if any
            var msg_id: types.MsgId = 0;
            {
                const store = c.storeWriteBegin();
                defer c.storeWriteEnd();
                var it = store.root.first;
                while (it) |e| : (it = e.next) {
                    if (e.kind == .launch_msg_id and e.os_id == ev.code) {
                        msg_id = e.src_msg_id;
                        store.release(e);
                        break;
                    }
                }
            }
            if (msg_id != 0 and c.launch_or_attach_counter > 0) c.launch_or_attach_counter -= 1;
            c.process_counter += 1;
            try out.append(arena, .{ .kind = .new_proc, .msg_id = msg_id, .entity = ev.process, .arch = ev.arch, .os_id = ev.code });
        },
        .create_thread => try out.append(arena, .{
            .kind = .new_thread,
            .msg_id = msg.msg_id,
            .entity = ev.thread,
            .parent = ev.process,
            .arch = ev.arch,
            .os_id = ev.code,
            .stack_base = ev.stack_pointer,
            .tls_root = ev.tls_root_vaddr,
            .rip_vaddr = ev.instruction_pointer,
            .string = ev.string,
        }),
        .load_module => if (types.isStub(ev.process)) try loadStubModule(c, arena, msg, ev, &out) else try loadModule(c, arena, msg, ev, null, &out),
        .exit_process => {
            c.launcher.output.settle();
            if (c.process_counter > 0) c.process_counter -= 1;
            try out.append(arena, .{ .kind = .end_proc, .msg_id = msg.msg_id, .entity = ev.process, .u64_code = ev.code, .string = ev.string });
        },
        .exit_thread => try out.append(arena, .{ .kind = .end_thread, .msg_id = msg.msg_id, .entity = ev.thread, .os_id = ev.code }),
        .unload_module => {
            c.modules.evict(ev.module);
            var key: info.Key = .zero;
            if (c.store.fromHandle(ev.module)) |m| key = try c.dbgiKeyFromModule(m);
            try out.append(arena, .{ .kind = .end_module, .msg_id = msg.msg_id, .entity = ev.module });
            if (!key.isZero()) c.di.close(key, false);
        },
        .debug_string => {
            c.launcher.output.settle();
            try out.append(arena, .{ .kind = .debug_string, .msg_id = msg.msg_id, .entity = ev.thread, .parent = ev.process, .string = ev.string });
        },
        .set_thread_name => try out.append(arena, .{ .kind = .thread_name, .msg_id = msg.msg_id, .entity = ev.thread, .parent = ev.process, .string = ev.string, .os_id = ev.code }),
        .set_thread_color => try out.append(arena, .{ .kind = .thread_color, .msg_id = msg.msg_id, .entity = ev.thread, .parent = ev.process, .os_id = ev.code, .rgba = @truncate(ev.user_data) }),
        .set_vaddr_range_note => try out.append(arena, .{ .kind = .set_vaddr_range_note, .msg_id = msg.msg_id, .parent = ev.process, .vaddr_rng = .{ .min = ev.address, .max = ev.address +| ev.size }, .string = ev.string }),
        .set_breakpoint, .unset_breakpoint => try out.append(arena, .{
            .kind = if (ev.kind == .set_breakpoint) .set_breakpoint else .unset_breakpoint,
            .entity = ev.thread,
            .parent = ev.process,
            .vaddr_rng = .{ .min = ev.address, .max = ev.address +| ev.size },
            .bp_flags = .fromTrapFlags(ev.flags),
        }),
        else => {},
    }
    try c.pushEvents(out.items);
}

/// A module on a stub's machine, its image here where there is one.
fn loadStubModule(c: *Ctrl, arena: Allocator, msg: *const Msg, ev: demon.Event, out: *std.ArrayList(Event)) Allocator.Error!void {
    const image = try stub_images.find(c, arena, &ev, msg.path_maps);
    var mi: demon.ModuleInfo = if (ev.module_info) |p| p.* else .{};
    // another machine's share is not looked into for it
    if (paths.isShare(mi.debug_info_path)) mi.debug_info_path = paths.fileName(mi.debug_info_path);
    // the image named for what is in it
    if (std.mem.eql(u8, mi.debug_info_path, mi.module_path)) mi.debug_info_path = image orelse "";
    if (image) |path| mi.module_path = path;
    var here = ev;
    here.module_info = &mi;
    try loadModule(c, arena, msg, here, .{ .folder = paths.folder(mi.module_path), .has_image = image != null, .fetch = true }, out);
}

/// Whether the file at `path` may be the debug info of a module of a crash
/// dump or another machine: what the image itself has, or the PDB it names.
fn fits(c: *Ctrl, d: Elsewhere, mi: *const demon.ModuleInfo, path: []const u8) Allocator.Error!bool {
    if (!std.ascii.endsWithIgnoreCase(path, ".pdb") or std.mem.allEqual(u8, &mi.debug_info_guid, 0)) return d.has_image;
    return pdb_match.hasGuid(c.gpa, c.io, path, mi.debug_info_guid);
}

/// What is known of a module of a crash dump or another machine besides: the
/// dump's or the image's folder, whether the image's file is there, and
/// whether its PDB is fetched now.
pub const Elsewhere = struct { folder: []const u8, has_image: bool, fetch: bool };

/// A loaded module: its info stored, its first debug-info path picked and
/// opened, and the events saying so.
pub fn loadModule(c: *Ctrl, arena: Allocator, msg: *const Msg, ev: demon.Event, elsewhere: ?Elsewhere, out: *std.ArrayList(Event)) Allocator.Error!void {
    const mi: demon.ModuleInfo = if (ev.module_info) |p| p.* else .{};
    const module_path = try paths.normalized(arena, ev.string);
    const exe_timestamp = paths.props(c.io, if (types.isStub(ev.process)) mi.module_path else module_path).modified;

    // the PE x64 unwind data, read now
    var pdatas: []u8 = &.{};
    if (mi.pe_intel_pdatas_vaddr_range.len() != 0) {
        pdatas = try arena.alloc(u8, @intCast(mi.pe_intel_pdatas_vaddr_range.len()));
        const got = c.read(ev.process, mi.pe_intel_pdatas_vaddr_range.min, pdatas);
        pdatas = pdatas[0..@intCast(got)];
    }

    // the first debug-info path that names a file with something in it. The
    // control layer names the image itself where it has a COFF symbol table;
    // that counts only with DWARF in it, as GCC writes the table without -g
    var candidates: std.ArrayList([]const u8) = .empty;
    const names_image = std.mem.eql(u8, mi.debug_info_path, mi.module_path);
    if (elsewhere) |d| if (mi.debug_info_path.len != 0 and !names_image) try candidates.append(arena, try arena.print("{s}/{s}", .{ d.folder, paths.fileName(mi.debug_info_path) }));
    if (mi.debug_info_path.len != 0 and (!names_image or try embedded.hasDwarf(c.gpa, c.io, mi.module_path))) {
        if (!Io.Dir.path.isAbsolute(mi.debug_info_path)) {
            try candidates.append(arena, try arena.print("{s}/{s}", .{ paths.folder(mi.module_path), mi.debug_info_path }));
        }
        try candidates.append(arena, mi.debug_info_path);
    }
    const exe = if (mi.module_path.len != 0) mi.module_path else ev.string;
    const exe_no_ext = paths.chopLastDot(exe);
    try candidates.append(arena, try arena.print("{s}.pdb", .{exe_no_ext}));
    try candidates.append(arena, try arena.print("{s}.pdb", .{exe}));
    // converted with the image, which names it, before an RDI left of that
    if (try embedded.namesDwarf(c.gpa, c.io, exe)) try candidates.append(arena, exe);
    try candidates.append(arena, try arena.print("{s}.rdi", .{exe_no_ext}));
    try candidates.append(arena, try arena.print("{s}.rdi", .{exe}));
    // the symbol path's folders, then the symbol cache (#387)
    const places = if (c.di.symbols) |*s| try s.places(arena, paths.fileName(mi.debug_info_path), mi.debug_info_guid, mi.debug_info_age) else null;
    if (places) |p| {
        try candidates.appendSlice(arena, p.folders);
        if (p.cache.len != 0) try candidates.append(arena, p.cache);
    }
    var initial: []const u8 = "";
    for (candidates.items) |p| {
        const pr = paths.props(c.io, p);
        if (pr.modified != 0 and pr.size != 0) {
            if (elsewhere) |d| if (!try fits(c, d, &mi, p)) continue;
            initial = try paths.normalized(arena, p);
            break;
        }
    }
    // none found: the cache's, which the debug-info cache fetches as it loads
    if (initial.len == 0 and (if (elsewhere) |d| d.fetch else true)) if (places) |p| if (p.download) {
        initial = try paths.normalized(arena, p.cache);
    };

    const dbg_timestamp = paths.props(c.io, initial).modified;
    try c.modules.store(ev.module, .{
        .entry_point_voff = mi.entry_point_voff,
        .pdatas = pdatas,
        .local_debug_info_path = initial,
        .dbg_name = paths.fileName(mi.debug_info_path),
        .dbg_guid = mi.debug_info_guid,
        .dbg_age = mi.debug_info_age,
        .size = ev.size,
        // the names debug info on the disk has are better
        .exports = if (dbg_timestamp != 0) &.{} else if (types.isRemote(ev.process)) try elf_names.read(c, arena, mi.module_path) else try export_names.read(c, arena, ev.process, ev.address),
    });
    try out.append(arena, .{
        .kind = .new_module,
        .msg_id = msg.msg_id,
        .entity = ev.module,
        .parent = ev.process,
        .arch = ev.arch,
        .os_id = ev.code,
        .vaddr_rng = .{ .min = ev.address, .max = ev.address +| ev.size },
        .rip_vaddr = ev.address,
        .timestamp = exe_timestamp,
        .string = module_path,
        .tls_index = mi.tls_index,
        .tls_offset = mi.tls_offset,
    });
    try out.append(arena, .{
        .kind = .module_debug_info_path_change,
        .msg_id = msg.msg_id,
        .entity = ev.module,
        .parent = ev.process,
        .timestamp = dbg_timestamp,
        .string = initial,
    });
    // a module with no debug info found opens none, where the reference
    // opens an empty key
    if (initial.len != 0) try c.di.open(try c.di.keyFromPathTimestamp(initial, dbg_timestamp));
}

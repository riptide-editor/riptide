//! The `blocks` and `bits` lenses (#908): what a container keeps in blocks
//! or as single bits, seen as an array, for the views of the C++ libraries'.
//! `blocks(map, length, first, count)` is the `count` elements from number
//! `first` on of the blocks of `length` elements that `map` points to
//! pointers to, and `bits(words, first, count)` the bits from `first` on of
//! the words it points to, the lowest bit of a word first. Beside
//! `lens_links.zig`, whose elements are in linked nodes.

const std = @import("std");
const core = @import("../core.zig");
const keys = @import("keys.zig");
const cache = @import("cache.zig");
const kinds = @import("kinds.zig");
const ops = @import("ops.zig");
const build = @import("../ir/builder.zig");
const lower = @import("../ir/lower.zig");
const gen = @import("../ir/gen.zig");
const gen_access = @import("../ir/gen_access.zig");
const interpret = @import("../interpret.zig");

const Allocator = std.mem.Allocator;
const Ctx = @import("../Ctx.zig");
const Error = core.Error;
const Expr = core.Expr;
const IrTreeAndType = core.IrTreeAndType;

const Ext = struct {
    space: core.Space,
    /// Where the pointers to the blocks, or the words, are.
    at: u64,
    first: u64,
    count: u64,
    /// The elements of a block; 0 for bits.
    length: u64 = 0,
    element: core.TypeKey,
    /// Of an element, or of a word.
    size: u64,
    addr_size: u64,
};

fn number(c: *Ctx, a: Allocator, parent: ?*const IrTreeAndType, arg: *Expr) Error!?u64 {
    const tree = try gen.irtreeAndTypeFromExpr(c, a, parent, gen.default_rule, false, true, arg);
    const root = try build.resolveToValue(c, a, tree.mode, tree.root, tree.type_key);
    const got = try interpret.interpretNumber(c, try lower.bytecodeFromOplist(a, &try lower.fromIrtree(c, a, root)));
    return if (got.code == .unknown_value) null else got.value.int;
}

/// The numbers the lens is given and the address it is over; null where one
/// cannot be told.
fn read(c: *Ctx, parent: ?*const IrTreeAndType, irtree: *const IrTreeAndType, comptime bits: bool) Error!?Ext {
    const ptr_key = try ops.unwrap(c, irtree.type_key, ops.Unwrap.all_decorative);
    if (!kinds.isPointerOrRef(keys.kindFromKey(ptr_key))) return null;
    const under = try ops.unwrap(c, try ops.direct(c, ptr_key), ops.Unwrap.all_decorative);
    const args = (try cache.typeFromKey(c, irtree.type_key)).args orelse return null;
    if (args.len != if (bits) 2 else 3) return null;
    var scratch: std.heap.ArenaAllocator = .init(c.gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const root = try build.resolveToValue(c, sa, irtree.mode, irtree.root, ptr_key);
    const base = try interpret.interpretNumber(c, try lower.bytecodeFromOplist(sa, &try lower.fromIrtree(c, sa, root)));
    if (base.code == .unknown_value) return null;
    var out: Ext = .{
        .space = base.space,
        .at = base.value.int,
        .first = try number(c, sa, parent, args[args.len - 2]) orelse return null,
        .count = try number(c, sa, parent, args[args.len - 1]) orelse return null,
        .element = keys.basic(.bool),
        .size = keys.byteSizeFromKey(c, under),
        .addr_size = keys.byteSizeFromKey(c, ptr_key),
    };
    if (!bits) {
        if (!kinds.isPointerOrRef(keys.kindFromKey(under))) return null;
        out.length = try number(c, sa, parent, args[0]) orelse return null;
        if (out.length == 0) return null;
        out.element = try ops.direct(c, under);
        out.size = keys.byteSizeFromKey(c, out.element);
    } else if (out.size == 0 or out.size > 8) return null;
    return out;
}

fn kept(a: Allocator, ext: ?Ext) Error!core.IrExt {
    const e = try a.create(Ext);
    e.* = ext orelse return .{};
    return .{ .user_data = e };
}

pub fn blocksIrext(c: *Ctx, a: Allocator, parent: ?*const IrTreeAndType, expr: *Expr, irtree: *const IrTreeAndType) Error!core.IrExt {
    _ = expr;
    return kept(a, try read(c, parent, irtree, false));
}

pub fn bitsIrext(c: *Ctx, a: Allocator, parent: ?*const IrTreeAndType, expr: *Expr, irtree: *const IrTreeAndType) Error!core.IrExt {
    _ = expr;
    return kept(a, try read(c, parent, irtree, true));
}

pub fn expandInfo(c: *Ctx, a: Allocator, eval: core.Eval, filter: []const u8) Error!core.TypeExpandInfo {
    _ = .{ c, a, filter };
    const ext: *const Ext = @ptrCast(@alignCast(eval.irtree.user_data orelse return .{}));
    return .{ .expr_count = ext.count };
}

/// The `size` bytes at `at` as a number; null where they cannot be read.
fn word(c: *Ctx, ext: *const Ext, at: u64, size: u64) ?u64 {
    var bytes: [8]u8 = @splat(0);
    if (!c.spaceRead(ext.space, bytes[0..@intCast(size)], null, .{ .min = at, .max = at +| size })) return null;
    return std.mem.readInt(u64, &bytes, .little);
}

/// `x[i]` is element `i`; everything else is the default access.
pub fn access(c: *Ctx, a: Allocator, overridden: ?*const IrTreeAndType, expr: *Expr, lhs_irtree: *const IrTreeAndType) Error!IrTreeAndType {
    if (expr.kind != .array_index) return gen_access.defaultAccess(c, a, overridden, expr, lhs_irtree);
    const ext: *const Ext = @ptrCast(@alignCast(lhs_irtree.user_data orelse return .{}));
    var scratch: std.heap.ArenaAllocator = .init(c.gpa);
    defer scratch.deinit();
    const idx = try number(c, scratch.allocator(), overridden, expr.last) orelse return .{};
    if (idx >= ext.count) return .{};
    const i = ext.first +% idx;
    if (ext.length == 0) {
        const in_word = ext.size * 8;
        const w = word(c, ext, ext.at +% i / in_word * ext.size, ext.size) orelse return .{};
        return .{ .root = try build.constU(a, (w >> @intCast(i % in_word)) & 1), .type_key = ext.element, .mode = .value };
    }
    const block = word(c, ext, ext.at +% i / ext.length *% ext.addr_size, @min(8, ext.addr_size)) orelse return .{};
    return .{ .root = try build.constU(a, block +% i % ext.length *% ext.size), .type_key = ext.element, .mode = .offset };
}

//! A function of the debuggee called (#870): its arguments converted to its
//! parameters' types, and the value from the table of calls that were made
//! (`calls.zig`); nothing is called here. Not the reference's, which calls
//! no function.

const std = @import("std");
const calls = @import("../calls.zig");
const core = @import("../core.zig");
const build = @import("builder.zig");
const expr_ = @import("../expr.zig");
const gen = @import("gen.zig");
const gen_call = @import("gen_call.zig");
const keys = @import("../types/keys.zig");
const kinds = @import("../types/kinds.zig");
const ops = @import("../types/ops.zig");
const cache = @import("../types/cache.zig");

const Expr = core.Expr;
const IrTreeAndType = core.IrTreeAndType;
const TypeKey = core.TypeKey;
const Unwrap = ops.Unwrap;
const Error = core.Error;

const max_args = 32;

pub const not_made = "Not called: press Return on it in Watch.";

/// `callee`, the called expression's tree, called with the arguments after
/// it; false where it is no function.
pub fn call(g: *gen.Gen, expr: *Expr, callee: *const IrTreeAndType, result: *IrTreeAndType) Error!bool {
    const c = g.c;
    var function = try plain(g, callee.type_key);
    const is_ptr = keys.kindFromKey(function) == .ptr;
    if (is_ptr) function = try plain(g, try ops.direct(c, function));
    const kind = keys.kindFromKey(function);
    if (kind != .function and kind != .method) return false;
    if (callee.mode == .null or callee.root.op == .stop) return false;
    const refuse = struct {
        fn f(gg: *gen.Gen, r: *IrTreeAndType, range: core.Range, text: []const u8) Error!bool {
            try r.msgs.push(gg.a, .interpretation_error, range, text);
            return true;
        }
    }.f;
    if (kind == .method) return refuse(g, result, expr.range, "Member functions are not called.");
    const t = try cache.typeFromKey(c, function);
    const params = t.param_type_keys orelse &.{};
    if (params.len != 0 and keys.kindFromKey(params[params.len - 1]) == .variadic) return refuse(g, result, expr.range, "Functions of any number of arguments are not called.");
    if (params.len > max_args) return refuse(g, result, expr.range, "The function takes too many arguments.");

    const returns = try plain(g, t.direct_type_key);
    const returns_kind = keys.kindFromKey(returns);
    const returns_nothing = returns_kind == .void or returns_kind == .null;
    if (!returns_nothing and scalarSize(g, returns) == null) return refuse(g, result, expr.range, "Functions that return a structure are not called.");
    if (c.unsure_calls != 0) return refuse(g, result, expr.range, "A function is not called where it may not be needed: after &&, ||, ? or in sizeof.");

    const at_tree = if (is_ptr) try build.resolveToValue(c, g.a, callee.mode, callee.root, callee.type_key) else callee.root;
    const at = try g.interpretTree(at_tree);
    if (at.code != .good) return refuse(g, result, expr.range, at.code.displayString());
    var args: std.ArrayList(calls.Arg) = .empty;
    var it = expr.first.next;
    while (!it.isNil()) : (it = it.next) {
        if (args.items.len == params.len) return refuse(g, result, expr.range, "The function takes fewer arguments.");
        const to = params[args.items.len];
        var tree = try g.subDefault(it);
        const had = tree.msgs.max_kind != .null;
        result.msgs.concatInPlace(&tree.msgs);
        if (tree.root.op == .stop or tree.mode == .null) {
            return if (had) true else refuse(g, result, it.range, "The argument has no value.");
        }
        const arg = switch (try argOf(g, result, it, &tree, to)) {
            .value => |v| v,
            .why => |text| return if (text.len == 0) true else refuse(g, result, it.range, text),
        };
        try args.append(g.a, arg);
    }
    if (args.items.len != params.len) return refuse(g, result, expr.range, "The function takes more arguments.");

    const table = c.base.calls orelse return refuse(g, result, expr.range, "Functions are not called here.");
    const value = try table.valueOf(.{ .id = try idOf(g, expr), .vaddr = at.value.int, .args = args.items }) orelse return refuse(g, result, expr.range, not_made);
    result.mode = .value;
    if (returns_nothing) {
        result.type_key = keys.basic(.void);
        result.root = try build.constU(g.a, 0);
        return true;
    }
    result.type_key = t.direct_type_key;
    result.root = try build.constU(g.a, value);
    if (kinds.isSigned(returns_kind) and kinds.isInteger(returns_kind) and keys.byteSizeFromKey(c, returns) < 8) result.root = try build.trunc(c, g.a, result.root, returns);
    return true;
}

fn idOf(g: *gen.Gen, expr: *Expr) Error!u64 {
    var h: std.hash.Wyhash = .init(g.c.interp.cfa);
    h.update(std.mem.asBytes(&g.c.base.thread_ip_voff));
    h.update(try expr_.toString(g.c, g.a, expr, ""));
    return h.final();
}

fn plain(g: *gen.Gen, key: TypeKey) Error!TypeKey {
    return ops.unwrap(g.c, key, Unwrap.modifiers | Unwrap.aliases | Unwrap.lenses | Unwrap.meta);
}

/// The size of a value given or returned in a register; null for others.
fn scalarSize(g: *gen.Gen, key: TypeKey) ?u8 {
    const kind = keys.kindFromKey(key);
    const is_scalar = kinds.isInteger(kind) or kinds.isPointerOrRef(kind) or kind == .@"enum" or kind == .bool or kind == .f32 or kind == .f64;
    const size = if (kinds.isPointerOrRef(kind)) g.c.base.thread_arch.bitSize() / 8 else keys.byteSizeFromKey(g.c, key);
    return if (is_scalar and size != 0 and size <= 8) @intCast(size) else null;
}

const Given = union(enum) { value: calls.Arg, why: []const u8 };

/// `tree` as a parameter of type `to` is given it.
fn argOf(g: *gen.Gen, result: *IrTreeAndType, expr: *Expr, tree: *IrTreeAndType, to: TypeKey) Error!Given {
    const c = g.c;
    const param = try plain(g, to);
    const param_kind = keys.kindFromKey(param);
    const size = scalarSize(g, param) orelse return .{ .why = "A structure is not given to a function." };
    const from = try plain(g, tree.type_key);
    const from_kind = keys.kindFromKey(from);
    const is_ref = param_kind == .lref or param_kind == .rref;
    // the address of what is in memory: a reference's, and an array's
    if ((is_ref and from_kind != .lref and from_kind != .rref) or (param_kind == .ptr and from_kind == .array)) {
        const r = if (tree.mode == .offset) try g.interpretTree(tree.root) else null;
        const x = r orelse return .{ .why = "The argument is not in the program's memory." };
        if (x.code != .good) return .{ .why = x.code.displayString() };
        if (!x.space.eql(c.base.thread_process_space)) return .{ .why = "The argument is not in the program's memory." };
        return .{ .value = .{ .value = x.value.int, .size = size } };
    }
    const converted: core.IrTreeAndType = if (is_ref) .{ .root = try build.resolveToValue(c, g.a, tree.mode, tree.root, tree.type_key), .mode = .value } else blk: {
        var r: IrTreeAndType = .{};
        try gen_call.castTo(g, expr.range, param, tree, &r);
        result.msgs.concatInPlace(&r.msgs);
        if (r.mode != .value) return .{ .why = "" };
        break :blk r;
    };
    const x = try g.interpretTree(converted.root);
    if (x.code != .good) return .{ .why = x.code.displayString() };
    const v = if (size == 8) x.value.int else x.value.int & (@as(u64, 1) << @intCast(size * 8)) - 1;
    return .{ .value = .{ .value = v, .size = size, .is_float = param_kind == .f32 or param_kind == .f64 } };
}

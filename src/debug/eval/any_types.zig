//! What a `std::any` of LLVM's or GCC's C++ library holds (#935). Its type
//! is told by its value alone: by the function it calls to handle what it
//! holds, a member of a template of that type, whose other name says
//! whether it is in the `any` itself or where that points. So this hook is
//! made for each value, where the others are made for each type.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const core = @import("core.zig");
const build = @import("ir/builder.zig");
const bundles = @import("bundles.zig");
const cache = @import("types/cache.zig");
const cpp_names = @import("cpp_names.zig");
const gen = @import("ir/gen.zig");
const keys = @import("types/keys.zig");
const ops = @import("types/ops.zig");
const template_name = @import("template_name.zig");

const Allocator = std.mem.Allocator;

/// How a library lays an `any` out.
const Layout = struct {
    /// The member with the function's address.
    handler: []const u8,
    storage: []const u8,
    /// The templates the function is a member of, by where the value is.
    inside: []const u8,
    outside: []const u8,
    /// The value's address in the storage, and the pointer to it.
    in_place: []const u8,
    pointer: []const u8,
};

const libcxx: Layout = .{
    .handler = "__h_",
    .storage = "__s_",
    .inside = "_SmallHandler",
    .outside = "_LargeHandler",
    .in_place = "&$.__s_",
    .pointer = "$.__s_.__ptr",
};

const gnu_cxx: Layout = .{
    .handler = "_M_manager",
    .storage = "_M_storage",
    .inside = "_Manager_internal",
    .outside = "_Manager_external",
    .in_place = "&$._M_storage",
    .pointer = "$._M_storage._M_ptr",
};

/// The hook expression of the value `value`, or null where it is no `any`
/// or what it holds is not known.
pub fn hookFromValue(g: *const gen.Gen, value: *const core.IrTreeAndType) core.Error!?[]const u8 {
    const c = g.c;
    const key = try ops.unwrap(c, value.type_key, ops.Unwrap.aliases | ops.Unwrap.modifiers);
    const kind = keys.kindFromKey(key);
    if (kind != .@"struct" and kind != .class) return null;
    const t = try cache.typeFromKey(c, key);
    const l: *const Layout = if (std.mem.eql(u8, t.name, "std::__1::any")) &libcxx else if (std.mem.eql(u8, t.name, "std::any")) &gnu_cxx else return null;
    for ([_][]const u8{ l.handler, l.storage }) |m| if ((try cache.memberFromName(c, key, m)).kind != .data_field) return null;

    const handler = (try bundles.parseFromString(c, try g.a.print("$.{s}", .{l.handler}))).expr;
    const tree = try gen.irtreeAndTypeFromExpr(c, g.a, value, gen.default_rule, true, true, handler);
    if (tree.mode == .null) return null;
    const at = try g.interpretTree(try build.resolveToValue(c, g.a, tree.mode, tree.root, tree.type_key));
    if (at.code == .unknown_value) return null;
    if (at.value.int == 0) return "\"empty\"";
    for (c.base.modules) |*m| {
        if (!(m.vaddr_range.min <= at.value.int and at.value.int < m.vaddr_range.max)) continue;
        const rdi = c.dbgInfoFromModule(m).rdi;
        const p = rdi.procedureFromVoff(at.value.int - m.vaddr_range.min);
        const held = heldBy(l, try riptide.debug.rdi.local.fullyQualifiedSymbol(g.a, rdi, p)) orelse return null;
        const text = try cpp_names.typeText(c, g.a, held.type) orelse return null;
        return try g.a.print("*(cast({s} *)({s}))", .{ text, if (held.inside) l.in_place else l.pointer });
    }
    return null;
}

const Held = struct { type: []const u8, inside: bool };

/// The type in the name of a handler, such as
/// `std::__1::__any_imp::_SmallHandler<int>::__handle`.
fn heldBy(l: *const Layout, name: []const u8) ?Held {
    for ([_][]const u8{ l.inside, l.outside }) |base| {
        const at = std.mem.find(u8, name, base) orelse continue;
        const rest = name[at..];
        if (rest.len <= base.len or rest[base.len] != '<') continue;
        // up to the bracket that closes it
        var depth: usize = 0;
        for (rest, 0..) |ch, i| switch (ch) {
            '<' => depth += 1,
            '>' => {
                depth -= 1;
                if (depth != 0) continue;
                const n = template_name.split(rest[0 .. i + 1]) orelse return null;
                return .{ .type = n.arg(0) orelse return null, .inside = std.mem.eql(u8, base, l.inside) };
            },
            else => {},
        };
    }
    return null;
}

const testing = std.testing;

test "eval: the type a handler of an any is of" {
    const small = heldBy(&libcxx, "std::__1::__any_imp::_SmallHandler<int>::__handle") orelse return error.TestUnexpectedResult;
    try testing.expect(small.inside);
    try testing.expectEqualStrings("int", small.type);
    const large = heldBy(&gnu_cxx, "std::any::_Manager_external<std::pair<int, std::vector<int> > >::_S_manage") orelse return error.TestUnexpectedResult;
    try testing.expect(!large.inside);
    try testing.expectEqualStrings("std::pair<int, std::vector<int> >", large.type);
    try testing.expectEqual(null, heldBy(&libcxx, "main"));
    try testing.expectEqual(null, heldBy(&libcxx, "_SmallHandler"));
}

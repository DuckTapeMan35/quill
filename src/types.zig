const std = @import("std");
const syntax = @import("syntax.zig");
const Diagnostic = @import("checker.zig").Diagnostic;

const Allocator = std.mem.Allocator;
const Effect = syntax.Effect;
const Param = syntax.Param;
const FnDecl = syntax.FnDecl;
const StructDecl = syntax.StructDecl;

const primitives = [_][]const u8{ "i64", "f64", "bool", "void" };

// Wrap a type: `own<Bar>`, `&Bar`, `&mut Bar`
const wrappers = [_][]const u8{ "own", "ref", "refmut" };

// Effects the other systems claim. Anything that is neither one of these nor a type is unknown.
const value_effects = [_][]const u8{ "keeps", "frees", "nullable", "from" };
const call_effects = [_][]const u8{ "fails", "io", "irrevocable" };

pub fn check(arena: Allocator, structs: []const StructDecl, fns: []const FnDecl, diagnostics: *std.ArrayList(Diagnostic)) Allocator.Error!void {
    var s: System = .{ .arena = arena, .structs = structs, .diagnostics = diagnostics };
    for (structs, 0..) |st, i| {
        s.where = try s.print("struct {s}", .{st.name});
        for (structs[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, st.name)) try s.report(try s.print("`{s}` is declared twice", .{st.name}), null);
        }
        for (st.fields) |field| try s.value(try s.print("`{s}`", .{field.name}), field.effects);
    }
    for (fns) |*f| {
        s.where = try s.print("fn {s}", .{f.name});
        for (f.params) |p| try s.value(try s.print("`{s}`", .{p.name}), p.effects);
        for (f.locals) |local| try s.value(try s.print("`{s}`", .{local.name}), local.effects);
        try s.value("the return value", f.returns);
        for (f.effects) |e| {
            if (!contains(&call_effects, e.name)) {
                try s.report(try s.print("unknown call effect `{s}`", .{e.name}), "call effects are `fails`, `io` and `irrevocable`");
            }
        }
    }
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

const System = struct {
    arena: Allocator,
    structs: []const StructDecl,
    diagnostics: *std.ArrayList(Diagnostic),
    where: []const u8 = "",

    fn print(s: *System, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(s.arena, fmt, args);
    }

    fn report(s: *System, message: []const u8, help: ?[]const u8) Allocator.Error!void {
        try s.diagnostics.append(s.arena, .{ .where = s.where, .message = message, .help = help });
    }

    fn is_type(s: *System, name: []const u8) bool {
        if (contains(&primitives, name)) return true;
        for (s.structs) |st| {
            if (std.mem.eql(u8, st.name, name)) return true;
        }
        return false;
    }

    fn value(s: *System, what: []const u8, effects: []const Effect) Allocator.Error!void {
        const reported = s.diagnostics.items.len;
        var found: ?[]const u8 = null;
        for (effects) |e| {
            const ty = try s.type_in(e) orelse continue;
            if (found) |first| {
                return s.report(try s.print("{s} has more than one type: `{s}` and `{s}`", .{ what, first, ty }), null);
            }
            found = ty;
        }
        // An unknown type already explains why there is none
        if (found == null and effects.len > 0 and s.diagnostics.items.len == reported) {
            try s.report(try s.print("{s} has no type", .{what}), "give it one, e.g. `[own<Bar>, keeps]`");
        }
    }

    fn type_in(s: *System, e: Effect) Allocator.Error!?[]const u8 {
        if (contains(&wrappers, e.name) and e.args.len == 1) {
            if (s.is_type(e.args[0])) return e.args[0];
            try s.report(try s.print("unknown type `{s}`", .{e.args[0]}), null);
            return null;
        }
        if (s.is_type(e.name)) return e.name;
        if (!contains(&value_effects, e.name)) try s.report(
            try s.print("`{s}` is neither a type nor a known effect", .{e.name}),
            null,
        );
        return null;
    }
};

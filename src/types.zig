const std = @import("std");
const syntax = @import("syntax.zig");
const Diagnostic = @import("checker.zig").Diagnostic;

const Allocator = std.mem.Allocator;
const Effect = syntax.Effect;
const Expr = syntax.Expr;
const FnDecl = syntax.FnDecl;
const StructDecl = syntax.StructDecl;

const primitives = [_][]const u8{ "i64", "f64", "bool", "void" };

// Effects the other systems claim. Anything that is neither one of these nor a type is unknown.
const value_effects = [_][]const u8{ "keeps", "frees", "nullable", "from" };
const call_effects = [_][]const u8{ "fails", "io", "irrevocable" };

const Type = struct {
    wrapper: Wrapper = .none,
    name: []const u8,

    const Wrapper = enum { none, own, ref, refmut };

    // The type whose fields and methods it has: `own<*Bar>` and `&Bar` are both `Bar` underneath
    fn base(t: Type) []const u8 {
        return std.mem.trimStart(u8, t.name, "*");
    }

    fn eql(a: Type, b: Type) bool {
        return a.wrapper == b.wrapper and std.mem.eql(u8, a.name, b.name);
    }

    pub fn format(t: Type, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (t.wrapper) {
            .none => try w.writeAll(t.name),
            .own => try w.print("own<{s}>", .{t.name}),
            .ref => try w.print("&{s}", .{t.name}),
            .refmut => try w.print("&mut {s}", .{t.name}),
        }
    }
};

pub fn check(arena: Allocator, structs: []const StructDecl, fns: []const FnDecl, diagnostics: *std.ArrayList(Diagnostic)) Allocator.Error!void {
    var s: System = .{ .arena = arena, .structs = structs, .fns = fns, .diagnostics = diagnostics };
    for (structs, 0..) |st, i| {
        s.where = try s.print("struct {s}", .{st.name});
        for (structs[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, st.name)) try s.report(try s.print("`{s}` is declared twice", .{st.name}), null);
        }
        for (st.fields) |field| _ = try s.value(try s.print("`{s}`", .{field.name}), field.effects);
    }
    for (fns) |*f| {
        s.where = try s.print("fn {s}", .{f.name});
        s.current = f;
        for (f.params) |p| _ = try s.value(try s.print("`{s}`", .{p.name}), p.effects);
        _ = try s.value("the return value", f.returns);
        for (f.effects) |e| {
            if (!contains(&call_effects, e.name)) {
                try s.report(try s.print("unknown call effect `{s}`", .{e.name}), "call effects are `fails`, `io` and `irrevocable`");
            }
        }
        for (f.locals) |local| {
            const declared = try s.value(try s.print("`{s}`", .{local.name}), local.effects);
            const given = try s.type_of(local.value);
            const d = declared orelse continue;
            const g = given orelse continue;
            if (g.eql(d)) continue;
            // `?own<Item> maybe = null;`
            if (std.mem.eql(u8, g.name, "null") and has(local.effects, "nullable")) continue;
            try s.report(
                try s.print("`{s}` is declared as `{f}`, but it's given `{f}`", .{ local.name, d, g }),
                try s.print("declare it as `{f} {s}`", .{ g, local.name }),
            );
        }
        for (f.expressions) |e| _ = try s.type_of(e);
    }
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn has(effects: []const Effect, name: []const u8) bool {
    for (effects) |e| {
        if (std.mem.eql(u8, e.name, name)) return true;
    }
    return false;
}

const System = struct {
    arena: Allocator,
    structs: []const StructDecl,
    fns: []const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
    where: []const u8 = "",
    current: ?*const FnDecl = null,

    fn print(s: *System, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(s.arena, fmt, args);
    }

    fn report(s: *System, message: []const u8, help: ?[]const u8) Allocator.Error!void {
        try s.diagnostics.append(s.arena, .{ .where = s.where, .message = message, .help = help });
    }

    fn find_struct(s: *System, name: []const u8) ?StructDecl {
        for (s.structs) |st| {
            if (std.mem.eql(u8, st.name, name)) return st;
        }
        return null;
    }

    fn is_type(s: *System, name: []const u8) bool {
        const base = std.mem.trimStart(u8, name, "*");
        return contains(&primitives, base) or s.find_struct(base) != null;
    }

    fn type_from(s: *System, e: Effect) ?Type {
        const wrapper = std.meta.stringToEnum(Type.Wrapper, e.name);
        if (wrapper) |w| if (w != .none and e.args.len == 1) {
            return if (s.is_type(e.args[0])) .{ .wrapper = w, .name = e.args[0] } else null;
        };
        // A bare pointer would be owned by nobody
        if (std.mem.startsWith(u8, e.name, "*")) return null;
        return if (s.is_type(e.name)) .{ .name = e.name } else null;
    }

    fn declared_type(s: *System, effects: []const Effect) ?Type {
        for (effects) |e| {
            if (s.type_from(e)) |t| return t;
        }
        return null;
    }

    fn value(s: *System, what: []const u8, effects: []const Effect) Allocator.Error!?Type {
        const reported = s.diagnostics.items.len;
        var found: ?Type = null;
        for (effects) |e| {
            const t = s.type_from(e) orelse {
                try s.report_unknown(e);
                continue;
            };
            if (found) |first| {
                try s.report(try s.print("{s} has more than one type: `{f}` and `{f}`", .{ what, first, t }), null);
                return null;
            }
            found = t;
        }
        // An unknown type already explains why there is none
        if (found == null and effects.len > 0 and s.diagnostics.items.len == reported) {
            try s.report(try s.print("{s} has no type", .{what}), "give it one, e.g. `[own<Bar>, keeps]`");
        }
        return found;
    }

    fn report_unknown(s: *System, e: Effect) Allocator.Error!void {
        if (std.meta.stringToEnum(Type.Wrapper, e.name)) |w| if (w != .none and e.args.len == 1) {
            return s.report(try s.print("unknown type `{s}`", .{std.mem.trimStart(u8, e.args[0], "*")}), null);
        };
        if (std.mem.startsWith(u8, e.name, "*")) {
            return s.report(
                try s.print("a pointer must be owned or borrowed, but `{s}` is neither", .{e.name}),
                try s.print("write `own<{s}>`", .{e.name}),
            );
        }
        if (!contains(&value_effects, e.name)) {
            try s.report(try s.print("`{s}` is neither a type nor a known effect", .{e.name}), null);
        }
    }

    fn type_of(s: *System, e: Expr) Allocator.Error!?Type {
        switch (e) {
            .name => |x| return s.type_of_name(x),
            .literal => |l| return switch (l) {
                .integer => .{ .name = "i64" },
                .float => .{ .name = "f64" },
                .boolean => .{ .name = "bool" },
                .null => .{ .name = "null" },
                .string => null,
            },
            .field => |f| {
                const t = try s.type_of(f.value) orelse return null;
                const st = s.find_struct(t.base()) orelse {
                    try s.report(try s.print("`{s}` has no fields, so it has no `{s}`", .{ t.base(), f.name }), null);
                    return null;
                };
                for (st.fields) |field| {
                    if (std.mem.eql(u8, field.name, f.name)) return s.declared_type(field.effects);
                }
                try s.report(try s.print("`{s}` has no field `{s}`", .{ st.name, f.name }), null);
                return null;
            },
            // Borrowing an owned pointer borrows what it points to
            .borrow => |b| {
                const t = try s.type_of(b.value) orelse return null;
                return .{ .wrapper = if (b.exclusive) .refmut else .ref, .name = t.base() };
            },
            .call => |c| {
                for (c.args) |a| _ = try s.type_of(a);
                const name = c.func orelse return null;
                for (s.fns) |f| {
                    if (std.mem.eql(u8, f.name, name)) return s.declared_type(f.returns);
                }
                return null;
            },
            .struct_literal => return null,
            .other => |parts| {
                for (parts) |p| _ = try s.type_of(p);
                return null;
            },
        }
    }

    fn type_of_name(s: *System, x: []const u8) ?Type {
        const f = s.current orelse return null;
        for (f.params) |p| {
            if (std.mem.eql(u8, p.name, x)) return s.declared_type(p.effects);
        }
        for (f.locals) |local| {
            if (std.mem.eql(u8, local.name, x)) return s.declared_type(local.effects);
        }
        return null;
    }
};

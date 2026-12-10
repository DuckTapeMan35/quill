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
const value_effects = [_][]const u8{ "keeps", "frees", "moves", "nullable", "from" };
const call_effects = [_][]const u8{ "fails", "io", "irrevocable" };

const Type = struct {
    wrapper: Wrapper = .none,
    name: []const u8,

    const Wrapper = enum { none, own, ref, refmut };

    fn base(t: Type) []const u8 {
        return std.mem.trimStart(u8, t.name, "*");
    }

    fn eql(a: Type, b: Type) bool {
        return a.wrapper == b.wrapper and std.mem.eql(u8, a.name, b.name);
    }

    fn is(t: Type, name: []const u8) bool {
        return t.wrapper == .none and std.mem.eql(u8, t.name, name);
    }

    fn is_null(t: Type) bool {
        return t.is("null");
    }

    fn is_number(t: Type) bool {
        return t.is("i64") or t.is("f64");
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
        for (st.effects) |e| {
            if (!std.mem.eql(u8, e.name, "own") or e.args.len != 0) {
                try s.report(try s.print("unknown struct effect `{s}`", .{e.name}), "the only struct effect is `own`");
            }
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
            const given = try s.type_of(local.value, declared);
            const d = declared orelse continue;
            const g = given orelse continue;
            if (g.eql(d)) continue;
            // `?own<Item> maybe = null;`
            if (g.is_null() and has(local.effects, "nullable")) continue;
            try s.report(
                try s.print("`{s}` is declared as `{f}`, but it's given `{f}`", .{ local.name, d, g }),
                try s.print("declare it as `{f} {s}`", .{ g, local.name }),
            );
        }
        const returns = s.declared_type(f.returns);
        for (f.uses) |use| try s.check_use(use, returns);
    }
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn eql_any(x: []const u8, options: []const []const u8) bool {
    return contains(options, x);
}

fn find_field(st: StructDecl, name: []const u8) ?syntax.StructField {
    for (st.fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return field;
    }
    return null;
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
        try s.diagnostics.append(s.arena, .{
            .where = s.where,
            .message = message,
            .help = help,
        });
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
        // A struct declared `own` needs cleanup wherever it is, so it's never a plain value
        if (found) |t| if (t.wrapper == .none) if (s.find_struct(t.name)) |st| if (st.is_owned()) {
            try s.report(
                try s.print("{s} is a `{s}`, which always needs cleanup, so it must be owned", .{ what, t.name }),
                try s.print("write `~{s}`", .{t.name}),
            );
        };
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

    fn check_use(s: *System, use: syntax.Use, returns: ?Type) Allocator.Error!void {
        switch (use) {
            .statement => |e| _ = try s.type_of(e, null),
            .condition => |e| {
                const t = try s.type_of(e, null) orelse return;
                if (!t.is("bool")) try s.report(try s.print("a condition must be a `bool`, but this one is `{f}`", .{t}), null);
            },
            .assign => |a| {
                const target = try s.type_of(a.target, null);
                const given = try s.type_of(a.value, target) orelse return;
                const t = target orelse return;
                if (!given.eql(t) and !given.is_null()) {
                    try s.report(try s.print("a `{f}` can't be assigned a `{f}`", .{ t, given }), null);
                }
            },
            .ret => |e| {
                const given = try s.type_of(e, returns) orelse return;
                const want = returns orelse return;
                if (!given.eql(want) and !given.is_null()) {
                    try s.report(try s.print("this returns `{f}`, but the function returns `{f}`", .{ given, want }), null);
                }
            },
        }
    }

    fn type_of(s: *System, e: Expr, want: ?Type) Allocator.Error!?Type {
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
                const t = try s.type_of(f.value, null) orelse return null;
                const st = s.find_struct(t.base()) orelse {
                    try s.report(try s.print("`{s}` has no fields, so it has no `{s}`", .{ t.base(), f.name }), null);
                    return null;
                };
                if (find_field(st, f.name)) |field| return s.declared_type(field.effects);
                try s.report(try s.print("`{s}` has no field `{s}`", .{ st.name, f.name }), null);
                return null;
            },
            // Borrowing an owned pointer borrows what it points to
            .borrow => |b| {
                const t = try s.type_of(b.value, null) orelse return null;
                return .{ .wrapper = if (b.exclusive) .refmut else .ref, .name = t.base() };
            },
            .call => |c| return s.type_of_call(c),
            .binary => |b| return s.type_of_binary(b.*),
            .unary => |u| {
                const t = try s.type_of(u.value, null) orelse return null;
                const ok = if (std.mem.eql(u8, u.op, "!")) t.is("bool") else t.is_number();
                if (!ok) {
                    const needs = if (std.mem.eql(u8, u.op, "!")) "a `bool`" else "a number";
                    try s.report(try s.print("`{s}` needs {s}, but this is `{f}`", .{ u.op, needs, t }), null);
                    return null;
                }
                return t;
            },
            .struct_literal => |fields| return s.type_of_struct_literal(fields, want),
            .other => |parts| {
                for (parts) |p| _ = try s.type_of(p, null);
                return null;
            },
        }
    }

    fn type_of_call(s: *System, c: Expr.Called) Allocator.Error!?Type {
        const f = s.find_fn(c.func orelse "") orelse {
            for (c.args) |a| _ = try s.type_of(a, null);
            return null;
        };
        const offset: usize = if (c.on_value) 1 else 0;
        for (c.args, 0..) |a, i| {
            const param = if (i + offset < f.params.len) f.params[i + offset] else {
                _ = try s.type_of(a, null);
                continue;
            };
            const want = s.declared_type(param.effects);
            const got = try s.type_of(a, want) orelse continue;
            const w = want orelse continue;
            if (!got.is_null() and !std.mem.eql(u8, got.base(), w.base())) {
                try s.report(
                    try s.print(
                        "`{s}` takes `{s}` as `{s}`, but it's given `{s}`",
                        .{ f.name, w.base(), param.name, got.base() },
                    ),
                    null,
                );
            }
        }
        return s.declared_type(f.returns);
    }

    fn type_of_binary(s: *System, b: Expr.Binary) Allocator.Error!?Type {
        const left = try s.type_of(b.left, null);
        const right = try s.type_of(b.right, null);
        const is_logic = eql_any(b.op, &.{ "&&", "||" });
        const is_order = eql_any(b.op, &.{ "<", ">", "<=", ">=" });
        const is_equality = eql_any(b.op, &.{ "==", "!=" });
        const result: ?Type = if (is_logic or is_order or is_equality) .{ .name = "bool" } else null;
        const l = left orelse return result;
        const r = right orelse return result;
        if (is_logic) {
            if (!l.is("bool") or !r.is("bool")) {
                try s.report(try s.print("`{s}` needs two `bool`s, but got `{f}` and `{f}`", .{ b.op, l, r }), null);
            }
            return result;
        }
        if (is_equality) {
            if (!l.eql(r)) try s.report(try s.print("`{s}` compares values of the same type, but got `{f}` and `{f}`", .{ b.op, l, r }), null);
            return result;
        }
        // Arithmetic and ordering: two numbers of the same type, with no conversions
        if (!l.is_number() or !l.eql(r)) {
            try s.report(try s.print("`{s}` needs two numbers of the same type, but got `{f}` and `{f}`", .{ b.op, l, r }), null);
            return result;
        }
        return result orelse l;
    }

    fn type_of_struct_literal(s: *System, fields: []const Expr.FieldValue, want: ?Type) Allocator.Error!?Type {
        const w = want orelse {
            for (fields) |f| _ = try s.type_of(f.value, null);
            return null;
        };
        const st = s.find_struct(w.base()) orelse {
            try s.report(try s.print("`{s}` isn't a struct, so it can't be given `.{{ ... }}`", .{w.base()}), null);
            return null;
        };
        for (fields) |f| {
            const field = find_field(st, f.name) orelse {
                try s.report(try s.print("`{s}` has no field `{s}`", .{ st.name, f.name }), null);
                _ = try s.type_of(f.value, null);
                continue;
            };
            const field_type = s.declared_type(field.effects);
            const got = try s.type_of(f.value, field_type) orelse continue;
            const ft = field_type orelse continue;
            if (!got.eql(ft) and !got.is_null()) {
                try s.report(try s.print("`.{s}` of `{s}` is `{f}`, but it's given `{f}`", .{ f.name, st.name, ft, got }), null);
            }
        }
        for (st.fields) |field| {
            if (field.has_default) continue;
            for (fields) |f| {
                if (std.mem.eql(u8, f.name, field.name)) break;
            } else try s.report(
                try s.print("`.{{ ... }}` leaves out `{s}`, which `{s}` has no default for", .{ field.name, st.name }),
                null,
            );
        }
        // A literal is the value itself, in place, and owned if its struct always needs cleanup
        return .{ .wrapper = if (st.is_owned()) .own else .none, .name = st.name };
    }

    fn find_fn(s: *System, name: []const u8) ?*const FnDecl {
        for (s.fns) |*f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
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

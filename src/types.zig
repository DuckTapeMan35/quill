const std = @import("std");
const syntax = @import("syntax.zig");
const Diagnostic = @import("checker.zig").Diagnostic;

const Allocator = std.mem.Allocator;
const Effect = syntax.Effect;
const Expr = syntax.Expr;
const FnDecl = syntax.FnDecl;
const StructDecl = syntax.StructDecl;

const primitives = [_][]const u8{ "i64", "f64", "u8", "bool", "void" };

// Effects the other systems claim. Anything that is neither one of these nor a type is unknown.
const value_effects = [_][]const u8{ "keeps", "frees", "moves", "nullable", "from" };
const call_effects = [_][]const u8{ "fails", "io", "irrevocable", "snapshot" };

// `name` is "Bar", "*Bar", "i64", or "[4]Bar" and "[]Bar" for arrays and slices; `null` is the type of the
// `null` literal
const Type = struct {
    wrapper: Wrapper = .none,
    name: []const u8,
    nullable: bool = false,
    static: bool = false, // a `&` to data that's there for the whole run and never changes

    const Wrapper = enum { none, own, ref, refmut };

    // The type whose fields and methods it has: `own<*Bar>` and `&Bar` are both `Bar` underneath
    fn base(t: Type) []const u8 {
        return std.mem.trimStart(u8, t.name, "*");
    }

    fn eql(a: Type, b: Type) bool {
        return a.wrapper == b.wrapper and a.nullable == b.nullable and a.static == b.static and std.mem.eql(u8, a.name, b.name);
    }

    fn unwrapped(t: Type) Type {
        var out = t;
        out.nullable = false;
        return out;
    }

    fn is(t: Type, name: []const u8) bool {
        return t.wrapper == .none and !t.nullable and std.mem.eql(u8, t.name, name);
    }

    fn is_null(t: Type) bool {
        return t.is("null");
    }

    fn is_number(t: Type) bool {
        return t.is("i64") or t.is("f64") or t.is("u8");
    }

    // `&[3]Point` passes as `&[]Point`: a borrowed array is a slice of all of it. Only a value that may be
    // null takes `null`, or another that may be null. Static data fits wherever a `&` does, but only
    // static data fits where it's wanted.
    fn accepts(want: Type, got: Type) bool {
        if (got.is_null()) return want.nullable;
        if (got.nullable and !want.nullable) return false;
        if (want.static and !got.static) return false;
        var w = want.unwrapped();
        var g = got.unwrapped();
        w.static = false;
        g.static = false;
        if (g.eql(w)) return true;
        return w.wrapper == g.wrapper and w.wrapper != .none and fits(w.name, g.name);
    }

    pub fn format(t: Type, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (t.nullable) try w.writeAll("?");
        if (t.static) return w.print("static<&{s}>", .{t.name});
        switch (t.wrapper) {
            .none => try w.writeAll(t.name),
            .own => try w.print("own<{s}>", .{t.name}),
            .ref => try w.print("&{s}", .{t.name}),
            .refmut => try w.print("&mut {s}", .{t.name}),
        }
    }
};

pub fn check(arena: Allocator, structs: []const StructDecl, fns: []const FnDecl, diagnostics: *std.ArrayList(Diagnostic)) Allocator.Error!void {
    var s: System = .{
        .arena = arena,
        .structs = structs,
        .fns = fns,
        .diagnostics = diagnostics,
    };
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
                try s.report(
                    try s.print("unknown call effect `{s}`", .{e.name}),
                    "call effects are `fails`, `io`, `irrevocable` and `snapshot`",
                );
            }
        }
        for (f.locals) |local| {
            const declared = try s.value(try s.print("`{s}`", .{local.name}), local.effects);
            const given = try s.type_of(local.value, declared);
            const d = declared orelse continue;
            const g = given orelse continue;
            if (d.accepts(g)) continue;
            try s.report(
                try s.print("`{s}` is declared as `{f}`, but it's given `{f}`", .{ local.name, d, g }),
                if (g.nullable)
                    unwrap_help
                else if (g.is_null())
                    try s.print("declare it as `?{f} {s}`", .{ d, local.name })
                else
                    try s.print("declare it as `{f} {s}`", .{ g, local.name }),
            );
        }
        const returns = s.declared_type(f.returns);
        for (f.uses) |use| try s.check_use(use, returns);
        for (f.captures) |c| {
            if (c.unwraps) continue;
            const t = try s.type_of(c.of orelse continue, null) orelse continue;
            if (s.items_of(t.base()) == null) {
                try s.report(try s.print("`{f}` isn't an array or a slice, so it can't be looped over", .{t}), null);
            }
        }
    }
}

const unwrap_help = "it may be null: unwrap it with `if (x) |v| { ... }` or `x orelse ...`";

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

// `[3]Point` fits where `[]Point` is wanted
fn fits(want: []const u8, got: []const u8) bool {
    if (std.mem.eql(u8, want, got)) return true;
    const w = array_parts(want) orelse return false;
    const g = array_parts(got) orelse return false;
    return w.length.len == 0 and std.mem.eql(u8, w.element, g.element);
}

const ArrayParts = struct { length: []const u8, element: []const u8 };

// "[4]Point" is 4 of "Point"; "[]Point" is a slice of them
fn array_parts(name: []const u8) ?ArrayParts {
    if (!std.mem.startsWith(u8, name, "[")) return null;
    const end = std.mem.indexOfScalar(u8, name, ']') orelse return null;
    return .{ .length = name[1..end], .element = name[end + 1 ..] };
}

fn with_null(t: Type, effects: []const Effect) Type {
    var out = t;
    out.nullable = has(effects, "nullable");
    return out;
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
        if (array_parts(name)) |parts| return s.element_type(parts.element) != null;
        const base = std.mem.trimStart(u8, name, "*");
        return contains(&primitives, base) or s.find_struct(base) != null;
    }

    fn element_type(s: *System, text: []const u8) ?Type {
        const t: Type = if (std.mem.startsWith(u8, text, "~"))
            .{ .wrapper = .own, .name = text[1..] }
        else if (std.mem.startsWith(u8, text, "&mut "))
            .{ .wrapper = .refmut, .name = text[5..] }
        else if (std.mem.startsWith(u8, text, "&"))
            .{ .wrapper = .ref, .name = text[1..] }
        else
            .{ .name = text };
        return if (s.is_type(t.name)) t else null;
    }

    fn items_of(s: *System, name: []const u8) ?Type {
        const parts = array_parts(name) orelse return null;
        return s.element_type(parts.element);
    }

    fn type_from(s: *System, e: Effect) ?Type {
        if (std.mem.eql(u8, e.name, "static") and e.args.len == 1) {
            var t = s.element_type(e.args[0]) orelse return null;
            if (t.wrapper != .ref) return null;
            t.static = true;
            return t;
        }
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
            if (s.type_from(e)) |t| return with_null(t, effects);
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
        if (found) |t| try s.check_array(what, t);
        if (found) |t| return with_null(t, effects);
        // An unknown type already explains why there is none
        if (found == null and effects.len > 0 and s.diagnostics.items.len == reported) {
            try s.report(try s.print("{s} has no type", .{what}), "give it one, e.g. `[own<Bar>, keeps]`");
        }
        return found;
    }

    fn check_array(s: *System, what: []const u8, t: Type) Allocator.Error!void {
        const parts = array_parts(t.name) orelse return;
        const item = s.element_type(parts.element) orelse return;
        if (parts.length.len == 0 and t.wrapper == .none) {
            try s.report(
                try s.print("a slice is always borrowed, but {s} is a plain `{s}`", .{ what, t.name }),
                try s.print("write `&{s}`, or `[N]{s}` for an array in place", .{ t.name, parts.element }),
            );
        }
        if (parts.length.len == 0 and t.wrapper == .own) {
            try s.report(
                try s.print(
                    "{s} is an owned slice, which needs allocators that make arrays, and those aren't built yet",
                    .{what},
                ),
                null,
            );
        }
        if (item.wrapper == .ref or item.wrapper == .refmut) {
            try s.report(try s.print("{s} holds references, and arrays of references aren't built yet", .{what}), null);
        }
        if (item.wrapper == .none) if (s.find_struct(item.name)) |st| if (st.is_owned()) {
            try s.report(
                try s.print("{s} holds `{s}`s, which always need cleanup, so they must be owned", .{ what, item.name }),
                try s.print("write `[{s}]~{s}`", .{ parts.length, item.name }),
            );
        };
    }

    fn report_unknown(s: *System, e: Effect) Allocator.Error!void {
        if (std.mem.eql(u8, e.name, "static")) {
            const inner = if (e.args.len == 1) e.args[0] else "";
            if (std.mem.startsWith(u8, inner, "&mut")) {
                return s.report("static data never changes, so it can't be borrowed with `&mut`", "write `static<&...>`");
            }
            if (std.mem.startsWith(u8, inner, "&")) return s.report(
                try s.print("unknown type `{s}`", .{inner[1..]}),
                null,
            );
            return s.report(
                try s.print("`static<...>` wraps a `&` reference, like `static<&[]u8>`, but this wraps `{s}`", .{inner}),
                "a plain value is copied, so it has nothing to keep alive",
            );
        }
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
                if (!t.is("bool")) try s.report(
                    try s.print("a condition must be a `bool`, but this one is `{f}`", .{t}),
                    if (t.nullable) "to use what it holds, unwrap it with `if (x) |v| { ... }`" else null,
                );
            },
            .unwrap => |e| {
                const t = try s.type_of(e, null) orelse return;
                if (!t.nullable) try s.report(
                    try s.print("`if (x) |v|` unwraps a value that may be null, but this one is `{f}`", .{t}),
                    "only a value declared with `?` can be null",
                );
            },
            .assign => |a| {
                const target = try s.type_of(a.target, null);
                const given = try s.type_of(a.value, target) orelse return;
                const t = target orelse return;
                if (!t.accepts(given)) {
                    try s.report(try s.print("a `{f}` can't be assigned a `{f}`", .{ t, given }), if (given.nullable) unwrap_help else null);
                }
            },
            .ret => |e| {
                const given = try s.type_of(e, returns) orelse return;
                const want = returns orelse return;
                if (!want.accepts(given)) {
                    try s.report(
                        try s.print("this returns `{f}`, but the function returns `{f}`", .{ given, want }),
                        if (given.nullable) unwrap_help else null,
                    );
                }
            },
        }
    }

    fn present(s: *System, t: Type, what: []const u8) Allocator.Error!?Type {
        if (!t.nullable) return t;
        try s.report(try s.print("`{f}` may be null, so {s} until it's unwrapped", .{ t, what }), unwrap_help);
        return null;
    }

    fn type_of(s: *System, e: Expr, want: ?Type) Allocator.Error!?Type {
        switch (e) {
            .name => |x| return s.type_of_name(x),
            .literal => |l| return switch (l) {
                .integer => |digits| try s.type_of_integer(digits, want),
                .float => .{ .name = "f64" },
                .char => .{ .name = "u8" },
                .boolean => .{ .name = "bool" },
                .null => .{ .name = "null" },
                // Its bytes are there for as long as the program runs, and can't be written
                .string => .{ .wrapper = .ref, .name = "[]u8", .static = true },
            },
            .field => |f| {
                const t = try s.present(try s.type_of(f.value, null) orelse return null, "it has no fields") orelse return null;
                if (array_parts(t.base()) != null and std.mem.eql(u8, f.name, "len")) return .{ .name = "i64" };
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
                const t = try s.present(try s.type_of(b.value, null) orelse return null, "it can't be borrowed") orelse return null;
                return .{ .wrapper = if (b.exclusive) .refmut else .ref, .name = t.base() };
            },
            .call => |c| return s.type_of_call(c),
            .binary => |b| return s.type_of_binary(b.*),
            .unary => |u| {
                const t = try s.type_of(u.value, null) orelse return null;
                const ok = if (std.mem.eql(u8, u.op, "!")) t.is("bool") else t.is("i64") or t.is("f64");
                if (!ok) {
                    const needs = if (std.mem.eql(u8, u.op, "!")) "a `bool`" else "an `i64` or an `f64`";
                    try s.report(try s.print("`{s}` needs {s}, but this is `{f}`", .{ u.op, needs, t }), null);
                    return null;
                }
                return t;
            },
            .struct_literal => |fields| return s.type_of_struct_literal(fields, want),
            .array_literal => |items| return s.type_of_array_literal(items, want),
            .deref => |pointer| {
                const t = try s.present(try s.type_of(pointer.*, null) orelse return null, "it has no `.*`") orelse return null;
                if (t.wrapper == .none and !std.mem.startsWith(u8, t.name, "*")) {
                    try s.report(try s.print("`{f}` isn't a reference or a pointer, so it has no `.*`", .{t}), null);
                    return null;
                }
                return .{ .name = t.base() };
            },
            .index => |ix| {
                const t = try s.type_of(ix.value, null);
                if (try s.type_of(ix.index, null)) |i| if (!i.is("i64")) {
                    try s.report(try s.print("an index must be an `i64`, but this one is `{f}`", .{i}), null);
                };
                const of = try s.present(t orelse return null, "it can't be indexed") orelse return null;
                return s.items_of(of.base()) orelse {
                    try s.report(try s.print("`{f}` isn't an array or a slice, so it can't be indexed", .{of}), null);
                    return null;
                };
            },
            .fallback => |f| {
                const t = try s.type_of(f.value, null) orelse {
                    _ = try s.type_of(f.other, null);
                    return null;
                };
                if (!t.nullable) {
                    try s.report(
                        try s.print(
                            "`orelse` gives a replacement for a value that may be null, but this one is `{f}`",
                            .{t},
                        ),
                        null,
                    );
                }
                const inner = t.unwrapped();
                const other = try s.type_of(f.other, inner) orelse return inner;
                if (inner.accepts(other)) return inner;
                // `a orelse b` with `b` also maybe null may still be null
                if (t.accepts(other)) return t;
                try s.report(try s.print("`orelse` gives `{f}` or `{f}`, which aren't the same type", .{ inner, other }), null);
                return null;
            },
            .other => |parts| {
                for (parts) |p| _ = try s.type_of(p, null);
                return null;
            },
        }
    }

    // An integer literal is an `i64`, or a `u8` where one is wanted, if it fits
    fn type_of_integer(s: *System, digits: []const u8, want: ?Type) Allocator.Error!Type {
        const w = (want orelse return .{ .name = "i64" }).unwrapped();
        if (!w.is("u8")) return .{ .name = "i64" };
        const plain = try std.mem.replaceOwned(u8, s.arena, digits, "_", "");
        const n = std.fmt.parseInt(u64, plain, 10) catch std.math.maxInt(u64);
        if (n > 255) try s.report(try s.print("`{s}` doesn't fit in a `u8`, which holds 0 to 255", .{digits}), null);
        return w;
    }

    fn type_of_call(s: *System, c: Expr.Called) Allocator.Error!?Type {
        const f = s.find_fn(c.func orelse "") orelse {
            for (c.args) |a| _ = try s.type_of(a, null);
            return null;
        };
        if (c.receiver) |r| if (try s.type_of(r.*, null)) |t| {
            _ = try s.present(t, "its methods can't be called");
        };
        const offset: usize = if (c.receiver != null) 1 else 0;
        for (c.args, 0..) |a, i| {
            const param = if (i + offset < f.params.len) f.params[i + offset] else {
                _ = try s.type_of(a, null);
                continue;
            };
            const want = s.declared_type(param.effects);
            const got = try s.type_of(a, want) orelse continue;
            const w = want orelse continue;
            if (got.is_null() or got.nullable) {
                if (!w.nullable) try s.report(
                    try s.print("`{s}` takes `{s}`, which can't be null, but it's given `{f}`", .{ f.name, param.name, got }),
                    if (got.nullable) unwrap_help else null,
                );
                if (got.is_null()) continue;
            }
            if (w.static and !got.static) try s.report(
                try s.print(
                    "`{s}` takes `{s}` as static data, which is there for the whole run, but it's given `{f}`",
                    .{ f.name, param.name, got },
                ),
                "pass a string literal, or something that's static already",
            );
            if (!fits(w.base(), got.base())) {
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
        // A literal on either side takes the other side's type: `c == 97` with `c: u8`
        const left_literal = b.left == .literal and b.left.literal == .integer;
        var left: ?Type = null;
        if (!left_literal) left = try s.type_of(b.left, null);
        const right = try s.type_of(b.right, left);
        if (left_literal) left = try s.type_of(b.left, right);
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
            // `maybe == null`
            if ((l.is_null() and r.nullable) or (r.is_null() and l.nullable)) return result;
            if (!l.eql(r)) {
                try s.report(try s.print("`{s}` compares values of the same type, but got `{f}` and `{f}`", .{ b.op, l, r }), null);
            } else if (!l.is_number() and !l.is("bool")) {
                try s.report(
                    try s.print("`{s}` compares numbers, bytes and `bool`s, but got `{f}`", .{ b.op, l }),
                    "compare what's inside one by one",
                );
            }
            return result;
        }
        // Arithmetic and ordering: two numbers of the same type, with no conversions
        if (!l.is_number() or !l.eql(r)) {
            try s.report(try s.print("`{s}` needs two numbers of the same type, but got `{f}` and `{f}`", .{ b.op, l, r }), null);
            return result;
        }
        return result orelse l;
    }

    fn type_of_array_literal(s: *System, items: []const Expr, want: ?Type) Allocator.Error!?Type {
        const w = want orelse {
            for (items) |item| _ = try s.type_of(item, null);
            return null;
        };
        const parts = array_parts(w.base()) orelse {
            try s.report(try s.print("`{s}` isn't an array, so it can't be given `.{{ a, b }}`", .{w.base()}), null);
            return null;
        };
        const element = s.element_type(parts.element) orelse return null;
        const length = std.fmt.parseInt(usize, parts.length, 10) catch {
            try s.report(
                try s.print(
                    "a slice can't be given `.{{ a, b }}`; give it an array, e.g. `[{d}]{s}`",
                    .{ items.len, parts.element },
                ),
                null,
            );
            return null;
        };
        if (length != items.len) {
            try s.report(try s.print("`{s}` holds {d} items, but it's given {d}", .{ w.base(), length, items.len }), null);
        }
        for (items) |item| {
            const got = try s.type_of(item, element) orelse continue;
            if (!element.accepts(got)) {
                try s.report(try s.print("the items of `{s}` are `{f}`, but one is `{f}`", .{ w.base(), element, got }), null);
            }
        }
        return .{ .name = w.base() };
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
        if (std.mem.eql(u8, st.name, syntax.allocator_type)) {
            try s.report(
                try s.print("an `{s}` can't be built with `.{{ ... }}`", .{st.name}),
                "`main` is given one: `fn main(alloc: Allocator)`",
            );
            return null;
        }
        for (fields) |f| {
            const field = find_field(st, f.name) orelse {
                try s.report(try s.print("`{s}` has no field `{s}`", .{ st.name, f.name }), null);
                _ = try s.type_of(f.value, null);
                continue;
            };
            const field_type = s.declared_type(field.effects);
            const got = try s.type_of(f.value, field_type) orelse continue;
            const ft = field_type orelse continue;
            if (!ft.accepts(got)) {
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
        for (f.captures) |c| {
            if (std.mem.eql(u8, c.name, x)) return s.type_of_capture(c);
        }
        return null;
    }

    fn type_of_capture(s: *System, c: FnDecl.Captured) ?Type {
        const of = c.of orelse return .{ .name = "i64" };
        const t = (s.type_of(of, null) catch return null) orelse return null;
        const item = if (c.unwraps) t.unwrapped() else s.items_of(t.base()) orelse return null;
        return switch (c.kind) {
            .value => item,
            .ref => .{ .wrapper = .ref, .name = item.base() },
            .ref_mut => .{ .wrapper = .refmut, .name = item.base() },
        };
    }
};

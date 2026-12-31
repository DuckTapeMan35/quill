const std = @import("std");
const syntax = @import("syntax.zig");

const Diagnostic = @import("checker.zig").Diagnostic;
const Place = syntax.Place;
const Allocator = std.mem.Allocator;
const Effect = syntax.Effect;
const Expr = syntax.Expr;
const FnDecl = syntax.FnDecl;
const StructDecl = syntax.StructDecl;

const primitives = [_][]const u8{ "f64", "f32", "bool", "void" };

// Effects the other systems claim. Anything that is neither one of these nor a type is unknown.
const value_effects = [_][]const u8{ "keeps", "frees", "moves", "nullable", "from", "out", "into", "arena" };
const call_effects = [_][]const u8{ "fails", "io", "irrevocable", "snapshot", "undo", "staged", "suspends", "effect" };

const unwrap_help = "it may be null: unwrap it with `if (x) |v| { ... }` or `x orelse ...`";

// `name` is "Bar", "*Bar", "i64", or "[4]Bar" and "[]Bar" for arrays and slices; `null` is the type of the
// `null` literal
const Type = struct {
    wrapper: Wrapper = .none,
    name: []const u8,
    nullable: bool = false,
    static: bool = false, // a `&` to data that's there for the whole run and never changes
    arena: bool = false, // an allocator whose memory is borrowed from it, and freed all at once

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

    fn int(t: Type) ?syntax.Int {
        if (t.wrapper != .none or t.nullable) return null;
        return syntax.int_types.get(t.name);
    }

    fn is_number(t: Type) bool {
        return t.int() != null or t.is_float();
    }

    fn is_float(t: Type) bool {
        return t.is("f64") or t.is("f32");
    }

    fn is_c_pointer(t: Type) bool {
        return t.wrapper == .none and std.mem.startsWith(u8, t.name, "[*c]");
    }

    // `&[3]Point` passes as `&[]Point`: a borrowed array is a slice of all of it. Only a value that may be
    // null takes `null`, or another that may be null; a C pointer always may be. Static data fits
    // wherever a `&` does, but only static data fits where it's wanted.
    fn accepts(want: Type, got: Type) bool {
        if (got.is_null()) return want.nullable or want.is_c_pointer();
        // `[*c]u8` passes as `[*c]const u8`
        if (want.is_c_pointer() and got.is_c_pointer()) {
            return std.mem.eql(u8, c_pointee(want.name), c_pointee(got.name)) and (want.is_const() or !got.is_const());
        }
        if (got.nullable and !want.nullable) return false;
        if (want.static and !got.static) return false;
        // An arena's allocator works wherever an allocator does, but not the other way round
        if (want.arena and !got.arena) return false;
        var w = want.unwrapped();
        var g = got.unwrapped();
        w.static = false;
        g.static = false;
        w.arena = false;
        g.arena = false;
        if (g.eql(w)) return true;
        return w.wrapper == g.wrapper and w.wrapper != .none and fits(w.name, g.name);
    }

    fn is_const(t: Type) bool {
        return std.mem.startsWith(u8, t.name, "[*c]const ");
    }

    pub fn format(t: Type, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (t.nullable) try w.writeAll("?");
        if (t.static) return w.print("static<{s}{s}>", .{ if (t.wrapper == .ref) "&" else "", t.name });
        if (t.arena) return w.print("[{s}, arena]", .{t.name});
        switch (t.wrapper) {
            .none => try w.writeAll(t.name),
            .own => try w.print("own<{s}>", .{t.name}),
            .ref => try w.print("&{s}", .{t.name}),
            .refmut => try w.print("&mut {s}", .{t.name}),
        }
    }
};

pub fn check(
    arena: Allocator,
    structs: []const StructDecl,
    machines: []const syntax.Machine,
    fns: []const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
) Allocator.Error!void {
    var s: System = .{
        .arena = arena,
        .structs = structs,
        .fns = fns,
        .diagnostics = diagnostics,
    };
    for (fns) |f| if (f.defines()) |name| {
        try s.defined.put(arena, name, {});
        if (f.on_calls()) try s.on_calls.put(arena, name, {});
    };
    for (machines) |m| try s.defined.put(arena, m.name, {});
    for (structs, 0..) |st, i| {
        s.where = try s.print("struct {s}", .{st.name});
        s.place = st.place;
        for (structs[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, st.name)) try s.report(try s.print("`{s}` is declared twice", .{st.name}), null);
        }
        for (st.effects) |e| {
            if (!std.mem.eql(u8, e.name, "own") or e.args.len != 0) {
                try s.report(try s.print("unknown struct effect `{s}`", .{e.name}), "the only struct effect is `own`");
            }
        }
        if (std.mem.startsWith(u8, st.name, "std.io.Stream(")) try s.check_streamed(st);
        for (st.fields) |field| {
            const t = try s.value(try s.print("`{s}`", .{field.name}), field.effects) orelse continue;
            if (t.wrapper != .own and s.holds_refs(t)) try s.report(
                try s.print("`{s}` holds references, and fields that do aren't built yet", .{field.name}),
                null,
            );
        }
    }
    for (fns) |*f| {
        s.where = try s.print("fn {s}", .{f.name});
        s.current = f;
        s.place = f.place;
        if (f.builtin) |b| switch (b) {
            .node => |name| {
                s.where = try s.print("fn {s}", .{name});
                try s.check_node(s.find_fn(name).?, machines);
                continue;
            },
            .resource => |name| {
                const t: Type = .{ .name = name };
                if (s.needs_cleanup(t, &.{}) or s.refers(t, &.{})) try s.report(
                    try s.print("nodes can't share a `{f}`, since it owns or refers to something", .{t}),
                    "share a value, like a number, a `static<&[]u8>` or a struct of them",
                );
                continue;
            },
            else => {},
        };
        s.changed = .empty;
        for (f.uses) |use| try s.note_changes_in_use(use);
        for (f.locals) |local| if (local.value) |v| try s.note_changes(v);
        for (f.captures) |c| if (c.of) |of| {
            try s.note_changes(of);
            if (c.kind == .ref_mut) if (root(of)) |r| try s.changed.put(s.arena, r, {});
        };
        for (f.params) |p| {
            const t = try s.value(try s.print("`{s}`", .{p.name}), p.effects) orelse continue;
            if (t.wrapper == .none and s.holds_refs(t)) try s.report(
                try s.print("`{s}` is an array of references passed by value, which isn't built yet", .{p.name}),
                try s.print("borrow it: `&[]{s}`", .{array_parts(t.name).?.element}),
            );
        }
        if (try s.value("the return value", f.returns)) |t| if (t.wrapper == .none and s.holds_refs(t)) {
            try s.report("the return value holds references, and returning arrays of references isn't built yet", null);
        };
        for (f.effects) |e| {
            if (contains(&call_effects, e.name) or s.on_calls.contains(e.name)) continue;
            // The states system reads a transition
            if (s.defined.contains(e.name) and f.transition() != null) continue;
            if (s.defined.contains(e.name)) {
                try s.report(
                    try s.print("`{s}` is an effect on values, so it can't be put on a call", .{e.name}),
                    try s.print("an effect on calls is defined without a `symbol<...>`, or with `effect<spreads<{s}>>`", .{e.name}),
                );
                continue;
            }
            try s.report(
                try s.print("unknown call effect `{s}`", .{e.name}),
                "call effects are `fails`, `io`, `irrevocable`, `snapshot`, `undo`, `effect`, and those a program defines",
            );
        }
        try s.check_undo_effect(f);
        for (f.locals) |local| {
            s.place = local_place(f, local);
            const declared = try s.value(try s.print("`{s}`", .{local.name}), local.effects);
            const given = try s.type_of(local.value orelse continue, declared);
            s.enter(local.value.?);
            const d = declared orelse continue;
            const g = given orelse continue;
            if (d.accepts(g)) continue;
            try s.report(
                try s.print("`{s}` is declared as `{f}`, but it's given `{f}`", .{ local.name, d, g }),
                if (g.nullable)
                    unwrap_help
                else if (g.is_null())
                    try s.print("declare it as `{s}: ?{f}`", .{ local.name, d })
                else
                    try s.print("declare it as `{s}: {f}`", .{ local.name, g }),
            );
        }
        const returns = s.declared_type(f.returns);
        for (f.uses, f.used_at) |use, at| {
            s.place = at;
            try s.check_use(use, returns);
        }
        for (f.captures) |c| {
            if (c.unwraps) continue;
            const t = try s.type_of(c.of orelse continue, null) orelse continue;
            if (s.items_of(t.base()) == null) {
                try s.report(try s.print("`{f}` isn't an array or a slice, so it can't be looped over", .{t}), null);
            }
        }
    }
}

fn local_place(f: *const FnDecl, local: syntax.Local) ?Place {
    const p = f.place orelse return null;
    const len = std.mem.findScalar(u8, local.name, syntax.renamed_mark) orelse local.name.len;
    return .{ .path = p.path, .src = p.src, .start = local.at, .end = local.at + @as(u32, @intCast(len)) };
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
    if (!std.mem.startsWith(u8, name, "[") or std.mem.startsWith(u8, name, "[*c]")) return null;
    const end = std.mem.indexOfScalar(u8, name, ']') orelse return null;
    return .{ .length = name[1..end], .element = name[end + 1 ..] };
}

// What indexes, bounds and lengths are, so `xs[@intCast(c)]` knows what it converts to
const index_type: Type = .{ .name = "i64" };

// A string literal's bytes are there for as long as the program runs, and can't be written. A null
// byte follows them, so a literal is also a C string.
const static_bytes: Type = .{ .wrapper = .ref, .name = "[]u8", .static = true };

fn type_of_string(want: ?Type) Type {
    const w = want orelse return static_bytes;
    const c_string = w.is_c_pointer() and w.is_const() and std.mem.eql(u8, c_pointee(w.name), "u8");
    return if (c_string) w else static_bytes;
}

fn is_integer(t: Type) bool {
    return t.int() != null;
}

fn c_pointee(name: []const u8) []const u8 {
    const rest = name["[*c]".len..];
    return if (std.mem.startsWith(u8, rest, "const ")) rest["const ".len..] else rest;
}

fn int_name(arena: Allocator, n: syntax.Int) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{c}{d}", .{ @as(u8, if (n.signed) 'i' else 'u'), n.bits });
}

// The `T` of a `std.Build.Node(T)`
fn node_type(t: Type) ?[]const u8 {
    const prefix = "std.Build.Node(";
    if (t.wrapper != .none or t.nullable or !std.mem.startsWith(u8, t.name, prefix)) return null;
    return t.name[prefix.len .. t.name.len - 1];
}

fn is_tag(e: Expr) bool {
    return e == .literal and e.literal == .tag;
}

fn is_wrapping(op: []const u8) bool {
    return op.len == 2 and op[1] == '%';
}

fn is_shift(op: []const u8) bool {
    return std.mem.eql(u8, op, "<<") or std.mem.eql(u8, op, ">>");
}

fn known_float(e: Expr) ?f64 {
    return switch (e) {
        .literal => |l| switch (l) {
            .float => |digits| std.fmt.parseFloat(f64, digits) catch null,
            else => null,
        },
        .unary => |u| if (std.mem.eql(u8, u.op, "-")) if (known_float(u.value)) |x| -x else null else null,
        else => null,
    };
}

// Rounded toward zero; NaN fits nothing
fn fits_float(x: f64, to: syntax.Int) bool {
    const b = to.float_bounds();
    return (x > b.low or (b.inclusive and x == b.low)) and x < b.high;
}

fn holds(arena: Allocator, i: syntax.Int) Allocator.Error![]const u8 {
    if (i.magnitude_bits() < 127) return std.fmt.allocPrint(arena, "{d} to {d}", .{ i.min(), i.max() });
    if (i.signed) return std.fmt.allocPrint(arena, "-2^{d} to 2^{d} - 1", .{ i.bits - 1, i.bits - 1 });
    return std.fmt.allocPrint(arena, "0 to 2^{d} - 1", .{i.bits});
}

fn length_of(t: Type) ?i64 {
    const parts = array_parts(t.base()) orelse return null;
    return std.fmt.parseInt(i64, parts.length, 10) catch null;
}

fn root(e: Expr) ?[]const u8 {
    return switch (e) {
        .name => |n| n,
        .field => |f| root(f.value),
        .index => |ix| root(ix.value),
        .part => |p| root(p.value),
        .deref => |d| root(d.*),
        else => null,
    };
}

fn with_null(t: Type, effects: []const Effect) Type {
    var out = t;
    out.nullable = has(effects, "nullable");
    out.arena = has(effects, "arena");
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
    place: ?Place = null, // the expression being checked, or what holds it
    current: ?*const FnDecl = null,
    changed: std.StringHashMapUnmanaged(void) = .empty, // locals that are assigned or lent with `&mut`
    defined: std.StringHashMapUnmanaged(void) = .empty, // effects and states the program defines, which their systems claim
    on_calls: std.StringHashMapUnmanaged(void) = .empty, // the effects of calls among them

    fn print(s: *System, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(s.arena, fmt, args);
    }

    fn report(s: *System, message: []const u8, help: ?[]const u8) Allocator.Error!void {
        for (s.diagnostics.items) |d| {
            const there = if (d.place) |p| (if (s.place) |q| p.start == q.start else false) else s.place == null;
            if (there and std.mem.eql(u8, d.where, s.where) and std.mem.eql(u8, d.message, message)) return;
        }
        try s.diagnostics.append(s.arena, .{
            .where = s.where,
            .message = message,
            .place = s.place,
            .help = help,
        });
    }

    // Checks at `e` from here on, when it's known where that is
    fn enter(s: *System, e: Expr) void {
        const f = s.current orelse return;
        const span = (f.spans orelse return).get(e.key() orelse return) orelse return;
        s.place = .{ .path = f.place.?.path, .src = f.place.?.src, .start = span.start, .end = span.end };
    }

    // A field that isn't `pub` is its struct's own business: what it means is kept by the file that declares it
    fn check_public(s: *System, st: StructDecl, field: syntax.StructField) Allocator.Error!void {
        if (field.public) return;
        const f = s.current orelse return;
        if (std.mem.eql(u8, f.module, st.module)) return;
        try s.report(
            try s.print("`{s}` of `{s}` isn't `pub`, so only the file that declares `{s}` can use it", .{ field.name, st.name, st.name }),
            null,
        );
    }

    fn find_struct(s: *System, name: []const u8) ?StructDecl {
        for (s.structs) |st| {
            if (std.mem.eql(u8, st.name, name)) return st;
        }
        return null;
    }

    fn is_type(s: *System, name: []const u8) bool {
        if (std.mem.startsWith(u8, name, "[*c]")) return s.is_type(c_pointee(name));
        if (array_parts(name)) |parts| return s.element_type(parts.element) != null;
        const base = std.mem.trimStart(u8, name, "*");
        return contains(&primitives, base) or syntax.int_types.has(base) or s.find_struct(base) != null;
    }

    fn element_type(s: *System, text: []const u8) ?Type {
        const t: Type = if (std.mem.startsWith(u8, text, "~"))
            .{ .wrapper = .own, .name = text[1..] }
        else if (std.mem.startsWith(u8, text, "own<") and std.mem.endsWith(u8, text, ">"))
            .{ .wrapper = .own, .name = text["own<".len .. text.len - 1] }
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
        // `symbol<i64>` stands for any `i64` an effect is put on
        if (std.mem.eql(u8, e.name, "symbol") and e.args.len == 1) return s.element_type(e.args[0]);
        if (std.mem.eql(u8, e.name, "static") and e.args.len == 1) {
            var t = s.element_type(e.args[0]) orelse return null;
            // An allocator that's there for the whole run, like the system's pages
            if (t.wrapper != .ref and !t.is(syntax.allocator_type)) return null;
            t.static = true;
            return t;
        }
        const wrapper = std.meta.stringToEnum(Type.Wrapper, e.name);
        if (wrapper) |w| if (w != .none and e.args.len == 1) {
            return if (s.is_type(e.args[0])) .{ .wrapper = w, .name = e.args[0] } else null;
        };
        // A bare pointer would be owned by nobody
        if (std.mem.startsWith(u8, e.name, "*")) return null;
        if (s.says_variant(e)) return null;
        return if (s.is_type(e.name)) .{ .name = e.name } else null;
    }

    // `Shape<circle>`: which variant a tagged union is, which the variants system reads. It's the type too
    // when nothing else is, as in `s: Shape<circle>`.
    fn says_variant(s: *System, e: Effect) bool {
        if (e.args.len == 0) return false;
        const st = s.find_struct(e.name) orelse return false;
        return st.kind == .tagged_union;
    }

    fn variant_type(s: *System, effects: []const Effect) ?Type {
        for (effects) |e| if (s.says_variant(e)) return .{ .name = e.name };
        return null;
    }

    fn is_enum(s: *System, t: Type) bool {
        if (t.wrapper != .none) return false;
        const st = s.find_struct(t.name) orelse return false;
        return st.kind == .enumeration;
    }

    fn declared_type(s: *System, effects: []const Effect) ?Type {
        for (effects) |e| {
            if (s.type_from(e)) |t| return with_null(t, effects);
        }
        return s.variant_type(effects);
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
        if (found == null) found = s.variant_type(effects);
        // A struct declared `own` needs cleanup wherever it is, so it's never a plain value
        if (found) |t| if (t.wrapper == .none) if (s.find_struct(t.name)) |st| if (st.is_owned()) {
            try s.report(
                try s.print("{s} is a `{s}`, which always needs cleanup, so it must be owned", .{ what, t.name }),
                try s.print("write `~{s}`", .{t.name}),
            );
        };
        if (found) |t| try s.check_array(what, t);
        if (found) |t| if (has(effects, "arena") and !t.is(syntax.allocator_type)) {
            try s.report(try s.print(
                "{s} is a `{f}`, but `arena` says an allocator's memory is borrowed from it, so it goes on an `Allocator`",
                .{ what, t },
            ), null);
        };
        if (found) |t| return with_null(t, effects);
        // An unknown type already explains why there is none
        if (found == null and effects.len > 0 and s.diagnostics.items.len == reported) {
            try s.report(try s.print("{s} has no type", .{what}), "give it one, e.g. `[own<Bar>, keeps]`");
        }
        return found;
    }

    // What's sent on a stream stays sent when the call that sent it is undone, and with it what it made
    fn check_streamed(s: *System, st: StructDecl) Allocator.Error!void {
        const item = for (st.fields) |f| {
            if (std.mem.eql(u8, f.name, "kept")) break s.items_of((s.declared_type(f.effects) orelse return).name) orelse return;
        } else return;
        if (!s.needs_cleanup(item, &.{}) and !s.refers(item, &.{})) return;
        try s.report(
            try s.print("a stream can't carry `{f}`: what's sent stays sent, and what it owns or refers to can be undone", .{item}),
            "use a `std.io.Channel`, which delivers when the call that sends succeeds",
        );
    }

    // A build keeps what a node is given until it runs, and what it returns until the build ends
    fn check_node(s: *System, f: *const FnDecl, machines: []const syntax.Machine) Allocator.Error!void {
        for (f.params, 0..) |p, i| {
            if (i == 0 and syntax.takes_run(p)) continue;
            if (syntax.shared_type(p) != null) {
                for (p.effects) |e| for (machines) |m| if (std.mem.eql(u8, m.name, e.name)) try s.check_node_state(f, p, e, m);
                continue;
            }
            const t = s.declared_type(p.effects) orelse continue;
            if (!s.needs_cleanup(t, &.{}) and !s.refers(t, &.{})) continue;
            try s.report(
                try s.print(
                    "`{s}` is given `{s}` when the build runs it, so it can't be a `{f}`, which owns or refers to something",
                    .{ f.name, p.name, t },
                ),
                if (t.wrapper == .ref) "write `static<...>` for data that's there for the whole run, like a string literal" else null,
            );
        }
        const t = s.declared_type(f.returns) orelse return;
        if (!t.nullable and !s.needs_cleanup(t, &.{}) and !s.refers(t, &.{})) return;
        try s.report(
            try s.print("a node keeps what `{s}` returns for the nodes that use it, so it can't be a `{f}`", .{ f.name, t }),
            "return a value, or write a file with `run.write` and return that",
        );
    }

    fn check_node_state(s: *System, f: *const FnDecl, p: syntax.Param, e: Effect, m: syntax.Machine) Allocator.Error!void {
        if (e.args.len > 0 and std.mem.startsWith(u8, e.args[0], "_ -> ")) try s.report(
            try s.print("a node says which state `{s}` starts in, but `{s}` says any", .{ p.name, f.name }),
            try s.print("write `{s}<a -> b>`", .{m.name}),
        );
        for (m.states) |state| for (state.effects) |x| if (std.mem.eql(u8, x.name, "start")) return;
        try s.report(
            try s.print("`{s}` has no `start` state, so nothing says which one a resource begins in", .{m.name}),
            "mark one: `idle: start,`",
        );
    }

    fn refers(s: *System, t: Type, inside: []const []const u8) bool {
        if (t.static) return false;
        if (t.wrapper == .ref or t.wrapper == .refmut or t.is(syntax.allocator_type)) return true;
        if (s.items_of(t.name)) |item| return s.refers(item, inside);
        const st = s.find_struct(t.name) orelse return false;
        if (contains(inside, st.name)) return false;
        const deeper = std.mem.concat(s.arena, []const u8, &.{ inside, &.{st.name} }) catch return true;
        for (st.fields) |f| if (s.refers(s.declared_type(f.effects) orelse continue, deeper)) return true;
        return false;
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
        if (t.wrapper == .own and item.wrapper == .refmut) {
            try s.report(
                try s.print("{s} is an owned slice of `&mut` references, and only `&` ones can be kept in one yet", .{what}),
                null,
            );
        }
        if (item.wrapper == .none) if (s.find_struct(item.name)) |st| if (st.is_owned()) {
            try s.report(
                try s.print("{s} holds `{s}`s, which always need cleanup, so they must be owned", .{ what, item.name }),
                try s.print("write `[{s}]~{s}`", .{ parts.length, item.name }),
            );
        };
    }

    // `undo<remove>`: `remove` puts back what a call that succeeded did, if something fails later. Any
    // function can be one, for as many functions as it fits. An extern can't have one, since nothing
    // could check that it really undoes the extern.
    fn check_undo_effect(s: *System, f: *const FnDecl) Allocator.Error!void {
        var found = false;
        for (f.effects) |e| {
            if (!std.mem.eql(u8, e.name, "undo")) continue;
            if (found) return s.report(try s.print("`{s}` has more than one undo", .{f.name}), null);
            found = true;
            if (e.args.len != 1) return s.report("`undo` names the one function that undoes this one", "e.g. `undo<remove>`");
        }
        const name = f.undo() orelse return;
        const u = s.find_fn(name) orelse {
            return s.report(try s.print("`undo<{s}>` names `{s}`, which isn't declared", .{ name, name }), null);
        };
        if (f.body == null and f.builtin == null) {
            return s.report(try s.print("`{s}` is an extern, and nothing could check that `{s}` really undoes it", .{ f.name, name }), null);
        }
        if (u.can_fail()) try s.report(
            try s.print("`{s}` undoes `{s}`, so it can't fail: it runs while a failure is being put back", .{ name, f.name }),
            "handle its errors inside it",
        );
        if (u.suspends()) try s.report(
            try s.print("`{s}` undoes `{s}`, so it can't suspend: it runs while a failure is being put back", .{ name, f.name }),
            null,
        );
        if (s.declared_type(u.returns)) |t| if (!t.is("void")) {
            try s.report(try s.print("`{s}` undoes `{s}`, so there's nothing to return to, but it returns `{f}`", .{ name, f.name, t }), null);
        };
        try s.check_undo(u, f);
    }

    // An undo gets what the call was given, then what it returned. It may run long after the call, when
    // what a reference pointed at is gone, so it's given copies of that taken when the call returned,
    // and copies are only sound of plain values. It can't change memory: the log puts that back already.
    fn check_undo(s: *System, u: *const FnDecl, f: *const FnDecl) Allocator.Error!void {
        const result = if (s.declared_type(f.returns)) |t| if (t.is("void")) null else t else null;
        const expected = f.params.len + @intFromBool(result != null);
        if (u.params.len != expected) {
            return s.report(
                try s.print("`{s}` undoes `{s}`, so it takes what `{s}` is given{s}: {d} parameters, but it has {d}", .{
                    u.name, f.name, f.name, if (result != null) ", then what it returns" else "", expected, u.params.len,
                }),
                null,
            );
        }
        for (f.params, u.params[0..f.params.len]) |fp, up| {
            const given = s.declared_type(fp.effects) orelse continue;
            const taken = s.declared_type(up.effects) orelse continue;
            var want = given;
            if (want.wrapper == .refmut) want.wrapper = .ref;
            if (taken.wrapper == .refmut) {
                try s.report(
                    try s.print("an undo can't change memory, which is put back already, so `{s}` is taken as `{f}`", .{ up.name, want }),
                    null,
                );
            } else if (!want.eql(taken)) {
                try s.report(
                    try s.print("`{s}` is `{f}`, but `{s}` is given `{s}` as `{f}`", .{ up.name, taken, f.name, fp.name, want }),
                    null,
                );
            }
            if (!s.copyable(given)) try s.report(
                try s.print(
                    "`{s}` has an undo, which is given a copy of `{s}`, so `{s}` must be a plain value or a reference to one",
                    .{ f.name, fp.name, fp.name },
                ),
                "owned values, and values that hold references or own memory, can't be copied for an undo yet",
            );
        }
        const r = result orelse return;
        const last = u.params[u.params.len - 1];
        const taken = s.declared_type(last.effects) orelse return;
        if (!r.eql(taken)) try s.report(try s.print("`{s}` is `{f}`, but `{s}` returns `{f}`", .{ last.name, taken, f.name, r }), null);
        if (r.wrapper == .ref or r.wrapper == .refmut or s.holds_heap(r, &.{})) {
            try s.report(
                try s.print(
                    "`{s}` returns `{f}`, and undos of results that hold references or own memory aren't built yet",
                    .{ f.name, r },
                ),
                null,
            );
        }
        if (has(last.effects, "keeps")) try s.report(
            try s.print("an undo takes what `{s}` returned, so `{s}` can't be `keeps`", .{ f.name, last.name }),
            "free it, or give it away",
        );
    }

    fn copyable(s: *System, t: Type) bool {
        if (t.nullable or t.wrapper == .own) return false;
        if (t.wrapper == .none) return s.is_plain(t.name, &.{});
        return s.is_plain(t.base(), &.{});
    }

    // Copying it copies all of it: no references, nothing owned
    fn is_plain(s: *System, name: []const u8, inside: []const []const u8) bool {
        if (contains(&primitives, name) or syntax.int_types.has(name) or std.mem.eql(u8, name, syntax.allocator_type)) return true;
        // What C points it at isn't copied, as in C
        if (std.mem.startsWith(u8, name, "[*c]")) return true;
        if (array_parts(name)) |parts| {
            const item = s.element_type(parts.element) orelse return false;
            return item.wrapper == .none and s.is_plain(item.name, inside);
        }
        const st = s.find_struct(name) orelse return false;
        if (st.is_owned()) return false;
        if (contains(inside, st.name)) return true;
        const deeper = std.mem.concat(s.arena, []const u8, &.{ inside, &.{st.name} }) catch return false;
        for (st.fields) |field| {
            const t = s.declared_type(field.effects) orelse return false;
            if (t.wrapper != .none or t.nullable or !s.is_plain(t.name, deeper)) return false;
        }
        return true;
    }

    fn holds_heap(s: *System, t: Type, inside: []const []const u8) bool {
        if (t.wrapper == .own and (std.mem.startsWith(u8, t.name, "*") or std.mem.startsWith(u8, t.name, "[]"))) return true;
        if (s.items_of(t.name)) |item| return s.holds_heap(item, inside);
        const st = s.find_struct(t.base()) orelse return false;
        if (contains(inside, st.name)) return false;
        const deeper = std.mem.concat(s.arena, []const u8, &.{ inside, &.{st.name} }) catch return true;
        for (st.fields) |field| {
            if (s.holds_heap(s.declared_type(field.effects) orelse continue, deeper)) return true;
        }
        return false;
    }

    fn holds_refs(s: *System, t: Type) bool {
        const item = s.items_of(t.name) orelse return false;
        return item.wrapper == .ref or item.wrapper == .refmut;
    }

    // `inside`: the structs already being looked into, so a struct that holds another of itself ends
    fn needs_cleanup(s: *System, t: Type, inside: []const []const u8) bool {
        if (t.wrapper == .own) return true;
        if (t.wrapper != .none) return false;
        if (s.items_of(t.name)) |item| return s.needs_cleanup(item, inside);
        const st = s.find_struct(t.name) orelse return false;
        if (st.is_owned()) return true;
        if (contains(inside, st.name)) return false;
        const deeper = std.mem.concat(s.arena, []const u8, &.{ inside, &.{st.name} }) catch return true;
        for (st.fields) |f| {
            if (s.needs_cleanup(s.declared_type(f.effects) orelse continue, deeper)) return true;
        }
        return false;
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
        if (e.args.len > 0) if (s.find_struct(e.name)) |st| if (st.kind == .tagged_union) return;
        if (!contains(&value_effects, e.name) and !s.defined.contains(e.name)) {
            try s.report(try s.print("`{s}` is neither a type nor a known effect", .{e.name}), null);
        }
    }

    fn check_use(s: *System, use: syntax.Use, returns: ?Type) Allocator.Error!void {
        switch (use) {
            .statement, .condition, .unwrap, .ret => |e| s.enter(e),
            .assign => |a| s.enter(a.value),
            .walk => {},
        }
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
                if (a.op) |op| {
                    _ = try s.type_of_binary(.{ .op = op, .left = a.target, .right = a.value }, null);
                    return;
                }
                const target = try s.type_of(a.target, null);
                const given = try s.type_of(a.value, target) orelse return;
                const t = target orelse return;
                // `f.* = try open();` for an item of an owned slice of `~File`s: every `File` is owned anyway
                const always_owned = t.wrapper == .none and given.wrapper == .own and std.mem.eql(u8, t.name, given.name) and
                    if (s.find_struct(t.name)) |st| st.is_owned() else false;
                if (!t.accepts(given) and !always_owned) {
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
            .walk => |iterables| try s.check_walk(iterables),
        }
    }

    fn present(s: *System, t: Type, what: []const u8) Allocator.Error!?Type {
        if (!t.nullable) return t;
        try s.report(try s.print("`{f}` may be null, so {s} until it's unwrapped", .{ t, what }), unwrap_help);
        return null;
    }

    fn type_of(s: *System, e: Expr, want: ?Type) Allocator.Error!?Type {
        const outer = s.place;
        defer s.place = outer;
        s.enter(e);
        switch (e) {
            .name => |x| return s.type_of_name(x),
            .literal => |l| return switch (l) {
                .integer => |digits| try s.type_of_integer(digits, false, want),
                // An `f64`, or the `f32` wanted
                .float => if (want) |w| (if (w.unwrapped().is("f32")) Type{
                    .name = "f32",
                } else Type{
                    .name = "f64",
                }) else .{
                    .name = "f64",
                },
                .char => .{ .name = "u8" },
                .boolean => .{ .name = "bool" },
                .null => .{ .name = "null" },
                .string => type_of_string(want),
                .tag => |t| try s.type_of_tag(t, want),
            },
            .field => |f| {
                const t = try s.present(try s.type_of(f.value, null) orelse return null, "it has no fields") orelse return null;
                if (array_parts(t.base()) != null and std.mem.eql(u8, f.name, "len")) return .{ .name = "i64" };
                if (std.mem.eql(u8, f.name, "ptr")) if (try s.items_pointer(t)) |p| return p;
                const st = s.find_struct(t.base()) orelse {
                    try s.report(try s.print("`{s}` has no fields, so it has no `{s}`", .{ t.base(), f.name }), null);
                    return null;
                };
                if (find_field(st, f.name)) |field| {
                    try s.check_public(st, field);
                    if (st.kind != .structure and field.effects.len == 0) {
                        try s.report(try s.print("`{s}` of `{s}` holds nothing, so there's nothing to read", .{ f.name, st.name }), null);
                        return null;
                    }
                    return s.declared_type(field.effects);
                }
                try s.report(try s.print("`{s}` has no field `{s}`", .{ st.name, f.name }), null);
                return null;
            },
            // Borrowing an owned pointer borrows what it points to
            .borrow => |b| {
                if (b.value == .part) return s.type_of_part(b.value.part.*, b.exclusive);
                const t = try s.present(try s.type_of(b.value, null) orelse return null, "it can't be borrowed") orelse return null;
                return .{ .wrapper = if (b.exclusive) .refmut else .ref, .name = t.base(), .static = t.static and !b.exclusive };
            },
            .part => |p| {
                _ = try s.type_of_part(p.*, false);
                try s.report("part of an array or a slice can only be borrowed", "write `&items[1..3]` or `&mut items[1..3]`");
                return null;
            },
            .call => |c| return s.type_of_call(c),
            .binary => |b| return s.type_of_binary(b.*, want),
            .unary => |u| {
                if (std.mem.eql(u8, u.op, "~")) {
                    const t = try s.type_of(u.value, want) orelse return null;
                    if (t.int() == null) try s.report(try s.print("`~` flips the bits of an integer, but this is `{f}`", .{t}), null);
                    return t;
                }
                const negated = !std.mem.eql(u8, u.op, "!");
                const literal = u.value == .literal and u.value.literal == .integer;
                const t = if (negated and literal)
                    try s.type_of_integer(u.value.literal.integer, true, want)
                else
                    try s.type_of(u.value, if (negated) want else null) orelse return null;
                const wraps = is_wrapping(u.op);
                const ok = if (wraps)
                    t.int() != null
                else if (negated)
                    t.is_float() or (if (t.int()) |n| n.signed else false)
                else
                    t.is("bool");
                if (!ok) {
                    const needs = if (wraps) "an integer" else if (negated) "a signed integer or a float" else "a `bool`";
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
                const items = s.items_of(of.base()) orelse {
                    try s.report(try s.print("`{f}` isn't an array or a slice, so it can't be indexed", .{of}), null);
                    return null;
                };
                if (try s.known(ix.index)) |i| if (length_of(of)) |len| if (i < 0 or i >= len) {
                    try s.report(
                        try s.print("index {d} is out of bounds: the array has {d} items", .{ i, len }),
                        try s.print("its indexes run from 0 to {d}", .{len - 1}),
                    );
                };
                return items;
            },
            .conversion => |c| return s.type_of_conversion(c.*, want),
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
            .choice => |c| return s.type_of_choice(c.*, want),
            .other => |parts| {
                for (parts) |p| _ = try s.type_of(p, null);
                return null;
            },
        }
    }

    // A `switch` is on an integer or a `bool`, matched by values of its type, and gives what its arms give
    fn type_of_choice(s: *System, c: Expr.Choice, want: ?Type) Allocator.Error!?Type {
        const on = if (c.from_if) null else try s.type_of(c.value, null);
        // On an enum or a tagged union, which lowering has matched each arm's variants against
        const variants = if (on) |t| (if (s.find_struct(t.base())) |st| st.is_enum_like() else false) else false;
        if (on) |t| if (!(is_integer(t) or t.is("bool") or variants)) {
            try s.report(try s.print(
                "a `switch` is on an integer, a byte, a `bool`, an enum or a tagged union, but this one is `{f}`",
                .{t},
            ), if (t.nullable) unwrap_help else null);
        };
        var given: ?Type = null;
        for (c.arms) |arm| {
            for (arm.patterns) |p| {
                if (variants) continue;
                const matched = try s.type_of(p, on) orelse continue;
                const t = on orelse continue;
                if (!t.eql(matched)) try s.report(try s.print("a `{f}` can't match a `{f}`", .{ matched, t }), null);
            }
            const gives = try s.type_of(arm.gives orelse continue, want orelse given) orelse continue;
            if (given) |g| {
                if (!g.accepts(gives)) try s.report(try s.print("the {s} give `{f}` and `{f}`, which aren't the same type", .{
                    if (c.from_if) "branches of this `if`" else "arms of this `switch`",
                    g,
                    gives,
                }), null);
            } else given = gives;
        }
        return given;
    }

    // A borrowed part of an array or a slice is a slice of its items
    fn type_of_part(s: *System, p: Expr.Part, exclusive: bool) Allocator.Error!?Type {
        for ([_]?Expr{ p.start, p.end }) |bound| {
            const t = try s.type_of(bound orelse continue, null) orelse continue;
            if (!t.is("i64")) try s.report(try s.print("the bounds of a part must be `i64`s, but this one is `{f}`", .{t}), null);
        }
        const of = try s.present(try s.type_of(p.value, null) orelse return null, "no part of it can be taken") orelse return null;
        const items = s.items_of(of.base()) orelse {
            try s.report(try s.print("`{f}` isn't an array or a slice, so no part of it can be taken", .{of}), null);
            return null;
        };
        const len = length_of(of);
        const start = try s.known(p.start);
        const end = if (p.end) |e| try s.known(e) else len;
        if (start) |a| if (a < 0) try s.report(try s.print("the part starts at {d}, before the first item", .{a}), null);
        if (start) |a| if (end) |b| if (a > b) try s.report(
            try s.print("the part starts at {d}, after its end at {d}", .{ a, b }),
            null,
        );
        if (end) |b| if (len) |n| if (b > n) try s.report(
            try s.print("the part ends at {d}, past the end: the array has {d} items", .{ b, n }),
            null,
        );
        // Part of an owned slice of `~File`s lends `~File`s, and of `&File`s lends `&File`s
        const wrapper = switch (items.wrapper) {
            .none => "",
            .own => "~",
            .ref => "&",
            .refmut => "&mut ",
        };
        return .{
            .wrapper = if (exclusive) .refmut else .ref,
            .name = try s.print("[]{s}{s}", .{ wrapper, items.name }),
            .static = of.static and !exclusive,
        };
    }

    fn type_of_conversion(s: *System, c: Expr.Conversion, want: ?Type) Allocator.Error!?Type {
        const from = try s.type_of(c.value, null) orelse return null;
        // An `f64`, or the `f32` wanted
        const float: Type = if (want) |w| (if (w.unwrapped().is("f32")) .{
            .name = "f32",
        } else .{
            .name = "f64",
        }) else .{
            .name = "f64",
        };
        if (c.to == .float_from_int) {
            if (!is_integer(from)) try s.report(try s.print("`@floatFromInt` converts an integer, but this is `{f}`", .{from}), null);
            return float;
        }
        if (c.to == .float_cast) {
            if (!from.is_float()) try s.report(try s.print("`@floatCast` converts an `f32` or an `f64`, but this is `{f}`", .{from}), null);
            if (want) |w| if (!w.unwrapped().is_float()) try s.report(
                try s.print("`@floatCast` gives a float, but `{f}` is wanted here", .{w.unwrapped()}),
                null,
            );
            return float;
        }
        // An enum's value, or a tagged union's tag, as its tag type
        if (c.to == .int_from_enum) {
            const st = s.find_struct(from.base()) orelse {
                try s.report(try s.print("`@intFromEnum` gives an enum's value, but this is `{f}`", .{from}), null);
                return null;
            };
            if (!st.is_enum_like()) {
                try s.report(try s.print("`@intFromEnum` gives an enum's value, but `{s}` isn't an enum", .{st.name}), null);
                return null;
            }
            return .{ .name = try int_name(s.arena, st.tag.?) };
        }
        // Checked when the program runs, unless the value is known
        if (c.to == .enum_from_int) {
            const w = (want orelse {
                try s.report("`@enumFromInt` takes its enum from where it's used, and nothing here says which", null);
                return null;
            }).unwrapped();
            const st = s.find_struct(w.base()) orelse {
                try s.report(try s.print("`@enumFromInt` gives an enum, but a `{f}` is wanted here", .{w}), null);
                return null;
            };
            if (st.kind != .enumeration) {
                try s.report(try s.print("`@enumFromInt` gives an enum, but `{s}` isn't one", .{st.name}), null);
                return null;
            }
            if (!is_integer(from)) try s.report(try s.print("`@enumFromInt` converts an integer, but this is `{f}`", .{from}), null);
            if (try s.known(c.value)) |n| {
                for (st.variants) |v| {
                    if (v.value == n) break;
                } else try s.report(try s.print("`{s}` has no variant whose value is {d}", .{ st.name, n }), null);
            }
            return .{ .name = st.name };
        }
        // Where a C pointer points, as in Zig
        if (c.to == .int_from_ptr) {
            if (!std.mem.startsWith(u8, from.base(), "[*c]")) try s.report(
                try s.print("`@intFromPtr` gives where a C pointer points, but this is `{f}`", .{from}),
                null,
            );
            return .{ .name = "usize" };
        }
        const wanted = want orelse {
            try s.report(
                try s.print("`{s}` takes its type from where it's used, and nothing here says which", .{c.name()}),
                try s.print("give it one, e.g. `n: i64 = {s}(x);`", .{c.name()}),
            );
            return null;
        };
        const to = wanted.unwrapped();
        if (!is_integer(to)) {
            try s.report(try s.print("`{s}` gives an integer, but `{f}` is wanted here", .{ c.name(), to }), null);
            return null;
        }
        if (c.to == .int_from_float) {
            if (!from.is_float()) try s.report(
                try s.print("`@intFromFloat` converts an `f32` or an `f64`, but this is `{f}`", .{from}),
                null,
            );
            if (known_float(c.value)) |x| if (!fits_float(x, to.int().?)) {
                try s.report(try s.print("`{d}` doesn't fit in `{f}`, even rounded toward zero", .{ x, to }), null);
            };
        } else {
            if (!is_integer(from)) try s.report(try s.print("`@intCast` converts an integer, but this is `{f}`", .{from}), null);
            const n = to.int().?;
            if (try s.known(c.value)) |x| if (x < n.min() or x > n.max()) {
                try s.report(try s.print("`{d}` doesn't fit in `{f}`, which holds {s}", .{ x, to, try holds(s.arena, n) }), null);
            };
        }
        return to;
    }

    // Lengths that can be worked out must agree, or the loop would panic as soon as it started
    fn check_walk(s: *System, iterables: []const syntax.Use.Iterable) Allocator.Error!void {
        var first: ?i64 = null;
        for (iterables) |iterable| {
            const len = switch (iterable) {
                .items => |e| length_of(try s.type_of(e, null) orelse continue),
                .range => |r| blk: {
                    for ([_]?Expr{ r.start, r.end }) |bound| {
                        const t = try s.type_of(bound orelse continue, null) orelse continue;
                        if (!t.is("i64")) try s.report(try s.print("the bounds of a range must be `i64`s, but this one is `{f}`", .{t}), null);
                    }
                    const a = try s.known(r.start) orelse continue;
                    const b = try s.known(r.end orelse continue) orelse continue;
                    break :blk std.math.sub(i64, b, a) catch continue;
                },
            } orelse continue;
            const before = first orelse {
                first = len;
                continue;
            };
            if (len != before) return s.report(
                try s.print("a `for` walks its iterables together, but one has {d} items and another {d}", .{ before, len }),
                "give them the same length",
            );
        }
    }

    // What an `i64` is, when everything needed is in scope: a literal, the length of an array, or a
    // local given such a value and never changed. The rest is only known when the program runs.
    fn known(s: *System, e: Expr) Allocator.Error!?i64 {
        return s.known_within(e, (s.current orelse return null).locals.len + 1);
    }

    // `depth` counts the locals followed, so a chain of them can't run forever
    fn known_within(s: *System, e: Expr, depth: usize) Allocator.Error!?i64 {
        switch (e) {
            .literal => |l| return switch (l) {
                .integer => |digits| syntax.integer_value(i64, digits),
                else => null,
            },
            .name => |n| {
                if (depth == 0 or s.changed.contains(n)) return null;
                var found: ?syntax.Local = null;
                for (s.current.?.locals) |local| {
                    if (!std.mem.eql(u8, local.name, n)) continue;
                    if (found != null) return null;
                    found = local;
                }
                const local = found orelse return null;
                const t = s.declared_type(local.effects) orelse return null;
                if (!t.is("i64")) return null;
                return s.known_within(local.value orelse return null, depth - 1);
            },
            .field => |f| {
                if (!std.mem.eql(u8, f.name, "len")) return null;
                return length_of(try s.type_of(f.value, null) orelse return null);
            },
            .conversion => |c| return if (c.to == .int_cast) s.known_within(c.value, depth) else null,
            .unary => |u| {
                if (!std.mem.eql(u8, u.op, "-")) return null;
                const v = try s.known_within(u.value, depth) orelse return null;
                return std.math.negate(v) catch null;
            },
            .binary => |b| {
                const x = try s.known_within(b.left, depth) orelse return null;
                const y = try s.known_within(b.right, depth) orelse return null;
                if (std.mem.eql(u8, b.op, "+")) return std.math.add(i64, x, y) catch null;
                if (std.mem.eql(u8, b.op, "-")) return std.math.sub(i64, x, y) catch null;
                if (std.mem.eql(u8, b.op, "*")) return std.math.mul(i64, x, y) catch null;
                return null;
            },
            else => return null,
        }
    }

    fn note_changes_in_use(s: *System, use: syntax.Use) Allocator.Error!void {
        switch (use) {
            .statement, .condition, .unwrap, .ret => |e| try s.note_changes(e),
            .assign => |a| {
                if (root(a.target)) |r| try s.changed.put(s.arena, r, {});
                try s.note_changes(a.target);
                try s.note_changes(a.value);
            },
            .walk => |iterables| for (iterables) |iterable| switch (iterable) {
                .items => |e| try s.note_changes(e),
                .range => |r| {
                    try s.note_changes(r.start);
                    if (r.end) |end| try s.note_changes(end);
                },
            },
        }
    }

    // `&mut n` lends `n` to something that may change it
    fn note_changes(s: *System, e: Expr) Allocator.Error!void {
        switch (e) {
            .name, .literal => {},
            .field => |f| try s.note_changes(f.value),
            .borrow => |b| {
                if (b.exclusive) if (root(b.value)) |r| try s.changed.put(s.arena, r, {});
                try s.note_changes(b.value);
            },
            .call => |c| {
                for (c.args) |a| try s.note_changes(a);
                if (c.receiver) |r| try s.note_changes(r.*);
            },
            .binary => |b| {
                try s.note_changes(b.left);
                try s.note_changes(b.right);
            },
            .unary => |u| try s.note_changes(u.value),
            .struct_literal => |fields| for (fields) |f| try s.note_changes(f.value),
            .array_literal, .other => |items| for (items) |item| try s.note_changes(item),
            .index => |ix| {
                try s.note_changes(ix.value);
                try s.note_changes(ix.index);
            },
            .part => |p| {
                try s.note_changes(p.value);
                try s.note_changes(p.start);
                if (p.end) |end| try s.note_changes(end);
            },
            .deref => |d| try s.note_changes(d.*),
            .conversion => |c| try s.note_changes(c.value),
            .fallback => |f| {
                try s.note_changes(f.value);
                try s.note_changes(f.other);
            },
            .choice => |c| {
                try s.note_changes(c.value);
                for (c.arms) |arm| if (arm.gives) |g| try s.note_changes(g);
            },
        }
    }

    // `xs.ptr` is where a slice's items start, for C. Only what's owned or lent mutably can be written through it.
    fn items_pointer(s: *System, t: Type) Allocator.Error!?Type {
        const parts = array_parts(t.name) orelse return null;
        if (parts.length.len > 0 or !s.is_type(parts.element)) return null;
        const writable = t.wrapper == .own or t.wrapper == .refmut;
        return .{ .name = try s.print("[*c]{s}{s}", .{ if (writable) "" else "const ", parts.element }) };
    }

    // An `i64`, or the integer type wanted if it holds the value: `-128` fits a `c_char`
    fn type_of_integer(s: *System, digits: []const u8, negated: bool, want: ?Type) Allocator.Error!Type {
        const w = (want orelse return index_type).unwrapped();
        const n = w.int() orelse return index_type;
        const magnitude: i128 = syntax.integer_value(u64, digits) orelse std.math.maxInt(i128);
        const x = if (negated) -magnitude else magnitude;
        if (x < n.min() or x > n.max()) {
            try s.report(
                try s.print("`{s}{s}` doesn't fit in `{f}`, which holds {s}", .{
                    if (negated) "-" else "",
                    digits,
                    w,
                    try holds(s.arena, n),
                }),
                null,
            );
        }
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
        // What a node is given is what its function takes
        const called = if (f.builtin) |b| (if (b == .node) b.node else f.name) else f.name;
        const offset: usize = if (c.receiver != null) 1 else 0;
        for (c.args, 0..) |a, i| {
            const param = if (i + offset < f.params.len) f.params[i + offset] else {
                _ = try s.type_of(a, null);
                continue;
            };
            const want = s.declared_type(param.effects);
            const got = try s.type_of(a, want) orelse continue;
            s.enter(a);
            const w = want orelse continue;
            if (node_type(got)) |gives| {
                if (w.is("std.Build.AnyNode")) continue;
                if (w.is("std.Build.AnyTarget") and std.mem.eql(u8, gives, "std.Build.Executable")) continue;
                if (f.builtin) |b| if (b == .node) {
                    if (!std.mem.eql(u8, gives, w.base())) try s.report(
                        try s.print("`{s}` takes `{f}` as `{s}`, but the node it's given returns `{s}`", .{ called, w, param.name, gives }),
                        null,
                    );
                    continue;
                };
            }
            if (w.is("std.Build.AnyTarget") and got.is("std.Build.Package")) continue;
            if (got.is_null() or got.nullable) {
                if (!w.accepts(.{ .name = "null" })) try s.report(
                    try s.print("`{s}` takes `{s}`, which can't be null, but it's given `{f}`", .{ called, param.name, got }),
                    if (got.nullable) unwrap_help else null,
                );
                if (got.is_null()) continue;
            }
            if (w.static and !got.static) try s.report(
                try s.print(
                    "`{s}` takes `{s}` as static data, which is there for the whole run, but it's given `{f}`",
                    .{ called, param.name, got },
                ),
                "pass a string literal, or something that's static already",
            );
            if (w.arena and !got.arena) try s.report(
                try s.print(
                    "`{s}` takes an arena's allocator as `{s}`, whose memory is borrowed from it, but it's given `{f}`",
                    .{ called, param.name, got },
                ),
                "an arena's allocator works where any allocator does, but not the other way round",
            );
            const c_pointer_fits = w.is_c_pointer() and w.accepts(got);
            if (!fits(w.base(), got.base()) and !c_pointer_fits) {
                try s.report(
                    try s.print(
                        "`{s}` takes `{s}` as `{s}`, but it's given `{s}`",
                        .{ called, w.base(), param.name, got.base() },
                    ),
                    null,
                );
            }
        }
        return s.declared_type(f.returns);
    }

    // `want`: the type wanted of the result, which arithmetic gives its literals: `dt: f32 = 1.0 / 60.0`
    fn type_of_binary(s: *System, b: Expr.Binary, want: ?Type) Allocator.Error!?Type {
        const is_logic = eql_any(b.op, &.{ "&&", "||" });
        const is_order = eql_any(b.op, &.{ "<", ">", "<=", ">=" });
        const is_equality = eql_any(b.op, &.{ "==", "!=" });
        const given: ?Type = if (is_logic or is_order or is_equality) null else if (want) |w| w.unwrapped() else null;
        if (is_shift(b.op)) return s.type_of_shift(b, given);
        if (is_equality and (is_tag(b.left) or is_tag(b.right))) return s.type_of_tag_comparison(b);
        // A literal on either side takes the other side's type: `c == 97` with `c: u8`
        const left_literal = b.left == .literal and (b.left.literal == .integer or b.left.literal == .float);
        var left: ?Type = null;
        if (!left_literal) left = try s.type_of(b.left, given);
        const right = try s.type_of(b.right, if (left_literal) given else left);
        if (left_literal) left = try s.type_of(b.left, right);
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
            if ((l.is_null() and r.accepts(l)) or (r.is_null() and l.accepts(r))) return result;
            if (!l.eql(r)) {
                try s.report(try s.print("`{s}` compares values of the same type, but got `{f}` and `{f}`", .{ b.op, l, r }), null);
            } else if (!l.is_number() and !l.is("bool") and !l.is_c_pointer() and !s.is_enum(l)) {
                const tagged = if (s.find_struct(l.base())) |st| st.kind == .tagged_union else false;
                try s.report(
                    try s.print("`{s}` compares numbers, bytes, `bool`s and enums, but got `{f}`", .{ b.op, l }),
                    if (tagged) "compare which variant it is: `x == .circle`" else "compare what's inside one by one",
                );
            }
            return result;
        }
        if (eql_any(b.op, &.{ "&", "|", "^" })) {
            if (l.int() == null or !l.eql(r)) {
                try s.report(try s.print("`{s}` needs two integers of the same type, but got `{f}` and `{f}`", .{ b.op, l, r }), null);
            }
            return l;
        }
        if (is_wrapping(b.op) and l.is_number() and l.int() == null) {
            try s.report(
                try s.print("`{s}` wraps integers that overflow, but this is `{f}`", .{ b.op, l }),
                try s.print("write `{s}`", .{b.op[0..1]}),
            );
            return l;
        }
        if (eql_any(b.op, &.{ "/", "%" }) and l.int() != null) if (try s.known(b.right)) |by| if (by == 0) {
            try s.report(try s.print("`{s}` divides by zero", .{b.op}), null);
        };
        // Arithmetic and ordering: two numbers of the same type, with no conversions
        if (!l.is_number() or !l.eql(r)) {
            try s.report(try s.print("`{s}` needs two numbers of the same type, but got `{f}` and `{f}`", .{ b.op, l, r }), null);
            return result;
        }
        return result orelse l;
    }

    // `x << n` is an `x`, with the bits shifted out lost. `n` is any integer under `x`'s bits, and a
    // literal is the type of `x`.
    fn type_of_shift(s: *System, b: Expr.Binary, given: ?Type) Allocator.Error!?Type {
        const l = try s.type_of(b.left, given) orelse return null;
        const r = try s.type_of(b.right, l) orelse return l;
        const n = l.int() orelse {
            try s.report(try s.print("`{s}` shifts the bits of an integer, but this is `{f}`", .{ b.op, l }), null);
            return l;
        };
        if (r.int() == null) {
            try s.report(try s.print("`{s}` shifts by an integer, but this is `{f}`", .{ b.op, r }), null);
            return l;
        }
        if (try s.known(b.right)) |by| if (by < 0 or by >= n.bits) {
            try s.report(try s.print("`{s}` shifts by {d}, but `{f}` has {d} bits", .{ b.op, by, l, n.bits }), "shift by less than that");
        };
        return l;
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
        if (st.kind == .enumeration) {
            try s.report(try s.print("`{s}` is an enum, so it's given a variant, like `.{s}`", .{ st.name, st.variants[0].name }), null);
            return null;
        }
        // A union holds one variant
        if (st.kind != .structure and fields.len != 1) {
            try s.report(try s.print("`.{{ ... }}` gives a `{s}` one variant, but this gives {d}", .{ st.name, fields.len }), null);
            for (fields) |f| _ = try s.type_of(f.value, null);
            return null;
        }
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
            try s.check_public(st, field);
            if (st.kind != .structure and field.effects.len == 0) {
                try s.report(try s.print("`{s}` of `{s}` holds nothing, so it's given as `.{s}`", .{ f.name, st.name, f.name }), null);
                continue;
            }
            const field_type = s.declared_type(field.effects);
            s.enter(f.value);
            const got = try s.type_of(f.value, field_type) orelse continue;
            const ft = field_type orelse continue;
            if (!ft.accepts(got)) {
                try s.report(try s.print("`.{s}` of `{s}` is `{f}`, but it's given `{f}`", .{ f.name, st.name, ft, got }), null);
            }
        }
        if (st.kind == .structure) for (st.fields) |field| {
            if (field.has_default) continue;
            for (fields) |f| {
                if (std.mem.eql(u8, f.name, field.name)) break;
            } else try s.report(
                try s.print("`.{{ ... }}` leaves out `{s}`, which `{s}` has no default for", .{ field.name, st.name }),
                null,
            );
        };
        // A literal is the value itself, in place, and owned if its struct always needs cleanup
        return .{ .wrapper = if (st.is_owned()) .own else .none, .name = st.name };
    }

    // `.red` is a variant of the enum wanted, or of a tagged union when it holds nothing
    fn type_of_tag(s: *System, tag: Expr.Tag, want: ?Type) Allocator.Error!?Type {
        const name = tag.name;
        const st = if (tag.of) |of| s.find_struct(of).? else st: {
            const w = (want orelse {
                try s.report(
                    try s.print("`.{s}` is a variant of an enum, but nothing here says which", .{name}),
                    "give it a type, like `c: Color = .red`",
                );
                return null;
            }).unwrapped();
            break :st s.find_struct(w.base()) orelse {
                try s.report(try s.print("`.{s}` is a variant of an enum, but a `{f}` is wanted here", .{ name, w }), null);
                return null;
            };
        };
        if (!st.is_enum_like()) {
            try s.report(try s.print("`.{s}` is a variant of an enum, but a `{s}` is wanted here", .{ name, st.name }), null);
            return null;
        }
        const i = st.variant_index(name) orelse {
            try s.report(try s.print("`{s}` has no variant `{s}`", .{ st.name, name }), null);
            return null;
        };
        if (st.kind == .tagged_union) if (s.declared_type(st.fields[i].effects)) |payload| {
            try s.report(
                try s.print("`{s}` of `{s}` holds a `{f}`, so it's given with it", .{ name, st.name, payload }),
                try s.print("write `.{{ .{s} = ... }}`", .{name}),
            );
        };
        return .{ .name = st.name };
    }

    // `shape == .circle`: whether a value is that variant, for an enum or a tagged union
    fn type_of_tag_comparison(s: *System, b: Expr.Binary) Allocator.Error!?Type {
        const tag = (if (b.right == .literal and b.right.literal == .tag) b.right.literal.tag else b.left.literal.tag).name;
        const other = if (b.right == .literal and b.right.literal == .tag) b.left else b.right;
        const t = try s.type_of(other, null) orelse return .{ .name = "bool" };
        const st = s.find_struct(t.base()) orelse {
            try s.report(try s.print("`{s}` compares a variant, but this is `{f}`", .{ b.op, t }), null);
            return .{ .name = "bool" };
        };
        if (!st.is_enum_like()) {
            try s.report(try s.print("`{s}` compares a variant, but `{s}` has none", .{ b.op, st.name }), null);
        } else if (st.variant_index(tag) == null) {
            try s.report(try s.print("`{s}` has no variant `{s}`", .{ st.name, tag }), null);
        }
        return .{ .name = "bool" };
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

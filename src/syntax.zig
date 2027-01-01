const std = @import("std");

pub const Place = @import("report.zig").Place;

pub const Effect = struct {
    name: []const u8,
    args: []const []const u8 = &.{},
};

pub const Param = struct {
    name: []const u8,
    effects: []const Effect, // bar: [own<Bar>, frees]
};

pub const Arg = union(enum) {
    value: []const u8, // f(x)
    ref: []const u8, // f(&x)
    ref_mut: []const u8, // f(&mut x)

    pub const Kind = std.meta.Tag(Arg);

    pub fn of(kind: Kind, x: []const u8) Arg {
        return switch (kind) {
            inline else => |k| @unionInit(Arg, @tagName(k), x),
        };
    }

    pub fn name(a: Arg) []const u8 {
        return switch (a) {
            inline else => |x| x,
        };
    }

    pub fn format(a: Arg, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (a) {
            .value => |x| try w.writeAll(x),
            .ref => |x| try w.print("&{s}", .{x}),
            .ref_mut => |x| try w.print("&mut {s}", .{x}),
        }
    }
};

pub const OnError = union(enum) {
    cannot_fail, // f(x);
    propagate, // try f(x);
    handle: []const Stmt, // f(x) catch { ... };
    replace: ?*const Call, // f(x) catch g(y)   null: a value that touches no state, f(x) catch 0
    cases: []const Case, // f(x) catch |e| switch (e) { ... }   f(x) catch |e| { ... }

    pub const Case = struct { errors: []const []const u8 = &.{}, body: []const Stmt, gives: bool = false };
};

pub const Call = struct {
    func: []const u8,
    args: []const Arg = &.{},
    on_error: OnError = .cannot_fail,
};

pub const Stmt = union(enum) {
    at: Place, // the statement in the source that what follows is from
    read: []const u8,
    write: []const u8,
    share: Share,
    build: []const u8,
    reassign: []const u8,
    borrow: Borrow, // r: &Bar = &x;   r: &mut Bar = &mut x;
    capture: Capture, // |item|  |&item|  |&mut item|   at the start of each pass of an item loop
    unwrap: Capture, // if (maybe) |p|   on the path where `maybe` isn't null
    none: []const u8, // on the path where `maybe` is null, and after `maybe = null;`
    call: Call,
    let_call: LetCall, // x: Bar = f(args);
    if_else: IfElse,
    loop: Loop,
    loop_break,
    loop_continue,
    ret,
    ret_value: []const u8,
    ret_computed,
    ret_error: []const u8, // return error.Name;
    ret_caught: Caught, // return e;   passes on the error a `catch` caught
    fill: []const u8, // for (xs) |&mut x| { x.* = 0; ... }   writes every item of `xs` before anything reads it
    evaluate: Evaluated, // every expression the body works out, where it does, for the effects system
    choose: Choose, // switch (n) { 0 => ..., else => ... }   n effect definitions; elsewhere it's an if per arm
    undefined: []const u8, // n: i64;   n: i64 = undefined;   declared with no value yet
    variant: Variant, // n = .none;   n = .{ .name = s };   a tagged union given one variant, so the others own nothing

    pub const Borrow = struct { ref: []const u8, target: []const u8, exclusive: bool = false };
    pub const Variant = struct { path: []const u8, name: []const u8 };
    pub const Caught = struct { func: []const u8, errors: []const []const u8 = &.{}, rest: bool = false };
    pub const LetCall = struct { name: []const u8, call: Call };
    pub const Share = struct { name: []const u8, source: []const u8 };
    pub const Capture = struct { name: []const u8, source: []const u8, kind: Arg.Kind };
    pub const IfElse = struct { then_body: []const Stmt, else_body: []const Stmt = &.{}, condition: ?Expr = null };
    pub const Loop = struct { condition: []const Stmt = &.{}, body: []const Stmt, takes: []const []const u8 = &.{} };
    pub const Evaluated = struct {
        value: Expr,
        into: ?[]const u8 = null,
        declares: bool = false,
        writes: ?Expr = null,
        returns: bool = false,
    };
    pub const Choose = struct { value: Expr, arms: []const Arm };
    pub const Arm = struct { patterns: []const Expr, body: []const Stmt };
};

pub const Expr = union(enum) {
    name: []const u8,
    literal: Literal,
    field: *const Field, // value.name
    borrow: *const Borrowed, // &value, &mut value
    call: Called, // try and catch give the call's own type
    binary: *const Binary, // a + b, a == b, a && b
    unary: *const Unary, // !a, -a
    struct_literal: []const FieldValue, // .{ .x = 1 }: which struct depends on where it's used
    array_literal: []const Expr, // .{ a, b }: how long an array depends on where it's used
    index: *const Index, // items[i]
    conversion: *const Conversion, // @floatFromInt(n), @intFromFloat(x), @intCast(n), @floatCast(x)
    part: *const Part, // items[1..3], which only means something borrowed
    deref: *const Expr, // value.*
    fallback: *const Fallback, // maybe orelse other
    choice: *const Choice, // switch (n) { 0 => a, else => b }
    other: []const Expr,

    // What tells it apart from every other, in `Spans`. Null when it holds nothing of its own, like `true`
    // or `f()`.
    pub fn key(e: Expr) ?usize {
        return switch (e) {
            .name => |x| @intFromPtr(x.ptr),
            .literal => |l| switch (l) {
                .integer, .float, .string, .char => |text| @intFromPtr(text.ptr),
                .tag => |t| @intFromPtr(t.name.ptr),
                .boolean, .null => null,
            },
            .call => |c| if (c.args.len > 0) @intFromPtr(c.args.ptr) else @intFromPtr(c.receiver orelse return null),
            .struct_literal => |fields| if (fields.len > 0) @intFromPtr(fields.ptr) else null,
            .array_literal, .other => |items| if (items.len > 0) @intFromPtr(items.ptr) else null,
            inline .field, .borrow, .binary, .unary, .index, .conversion, .part, .deref, .fallback, .choice => |p| @intFromPtr(p),
        };
    }

    // As written. `tag`: `.red`, a variant of whichever enum or union is wanted, or `Color.red`, of `Color`.
    pub const Literal = union(enum) { integer: []const u8, float: []const u8, string: []const u8, char: []const u8, boolean: bool, null, tag: Tag };
    pub const Tag = struct { name: []const u8, of: ?[]const u8 = null };
    pub const Field = struct { value: Expr, name: []const u8 };
    pub const Borrowed = struct { value: Expr, exclusive: bool };
    pub const Binary = struct { op: []const u8, left: Expr, right: Expr };
    pub const Unary = struct { op: []const u8, value: Expr };
    pub const FieldValue = struct { name: []const u8, value: Expr };
    pub const Index = struct { value: Expr, index: Expr };
    pub const Part = struct { value: Expr, start: Expr, end: ?Expr };
    pub const Fallback = struct { value: Expr, other: Expr };
    pub const Choice = struct {
        value: Expr,
        arms: []const Arm,
        // `if (c) a else b`: its arms are `true` and `else`, and the condition is checked as one
        from_if: bool = false,

        // `patterns` empty: `else`. `gives` null: a block or a `return`, or the `switch` gives no value.
        pub const Arm = struct { patterns: []const Expr, gives: ?Expr };
    };
    pub const Called = struct {
        func: ?[]const u8, // null when it can't be named
        args: []const Expr,
        receiver: ?*const Expr = null, // `bar.deinit()`: `bar` goes to the first parameter, so `args` start at the second
        handled: bool = false, // `f(x) catch ...`, whose work is undone where it fails
    };
    pub const Conversion = struct {
        to: To,
        value: Expr,

        pub const To = enum { float_from_int, int_from_float, int_cast, int_from_ptr, float_cast, int_from_enum, enum_from_int };

        pub fn name(c: Conversion) []const u8 {
            return switch (c.to) {
                .float_from_int => "@floatFromInt",
                .int_from_float => "@intFromFloat",
                .int_cast => "@intCast",
                .int_from_ptr => "@intFromPtr",
                .float_cast => "@floatCast",
                .int_from_enum => "@intFromEnum",
                .enum_from_int => "@enumFromInt",
            };
        }
    };
};

// Where each expression is, by its `key`
pub const Spans = std.AutoHashMapUnmanaged(usize, Span);
pub const Span = struct { start: u32, end: u32 };

pub const Use = union(enum) {
    statement: Expr,
    condition: Expr,
    unwrap: Expr,
    assign: Assign,
    ret: Expr,
    walk: []const Iterable, // for (items, 0..) |item, i|: walked together, so their lengths must agree

    // `op`: the `+` of `x += v`
    pub const Assign = struct { target: Expr, value: Expr, op: ?[]const u8 = null };
    pub const Iterable = union(enum) { items: Expr, range: Range };
    pub const Range = struct { start: Expr, end: ?Expr };
};

pub const Local = struct {
    name: []const u8,
    effects: []const Effect,
    value: ?Expr, // null: `n: i64;` or `n: i64 = undefined;`
    at: u32 = 0, // where its name is in the file, so code generation can tell declarations of one name apart
};

pub const StructField = struct {
    name: []const u8,
    effects: []const Effect,
    has_default: bool = false,
    public: bool = true, // unless a struct's isn't `pub`, when only its struct's file can name it
};

// `Conn = states { closed: [start, end], retrying: u8, open };`
pub const Machine = struct {
    name: []const u8,
    states: []const State,
    place: ?Place = null,

    pub const State = struct { name: []const u8, effects: []const Effect }; // `[start, end]`, `u8`
};

// A struct, an enum or a union. A union's fields are its variants, and a tagged union's are numbered in
// order; one that holds nothing has no effects.
pub const StructDecl = struct {
    name: []const u8,
    fields: []const StructField = &.{},
    effects: []const Effect = &.{}, // `File = struct: own { ... }`: on every value of it
    module: []const u8 = "", // the file that declares it, as `std.io`
    place: ?Place = null, // its name, or for one made for some types, what first named it
    kind: Kind = .structure,
    tag: ?Int = null, // what an enum, or a tagged union, holds which variant in
    variants: []const Variant = &.{}, // an enum's

    pub const Kind = enum { structure, enumeration, tagged_union, untagged_union };
    pub const Variant = struct { name: []const u8, value: i128 };

    // The variants of an enum or a tagged union, in order
    pub fn variant_names(st: StructDecl, arena: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
        const out = try arena.alloc([]const u8, if (st.kind == .enumeration) st.variants.len else st.fields.len);
        if (st.kind == .enumeration) {
            for (st.variants, out) |v, *name| name.* = v.name;
        } else for (st.fields, out) |f, *name| name.* = f.name;
        return out;
    }

    // Where `name` is among the variants, and so what a tagged union's tag is for it
    pub fn variant_index(st: StructDecl, name: []const u8) ?usize {
        if (st.kind == .enumeration) {
            for (st.variants, 0..) |v, i| if (std.mem.eql(u8, v.name, name)) return i;
            return null;
        }
        for (st.fields, 0..) |f, i| if (std.mem.eql(u8, f.name, name)) return i;
        return null;
    }

    pub fn is_enum_like(st: StructDecl) bool {
        return st.kind == .enumeration or st.kind == .tagged_union;
    }

    pub fn is_owned(st: StructDecl) bool {
        for (st.effects) |e| {
            if (std.mem.eql(u8, e.name, "own")) return true;
        }
        return false;
    }
};

// The bytes between the quotes of a string or char literal, with escapes turned into what they stand
// for. Null for an escape that isn't one of \n \t \r \0 \\ \' \" \xNN.
pub fn unescape(arena: std.mem.Allocator, quoted: []const u8) std.mem.Allocator.Error!?[]const u8 {
    const raw = quoted[1 .. quoted.len - 1];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] != '\\') {
            try out.append(arena, raw[i]);
            continue;
        }
        i += 1;
        if (i >= raw.len) return null;
        try out.append(arena, switch (raw[i]) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            '0' => 0,
            '\\', '\'', '"' => raw[i],
            'x' => blk: {
                if (i + 2 >= raw.len) return null;
                const byte = std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16) catch return null;
                i += 2;
                break :blk byte;
            },
            else => return null,
        });
    }
    return out.items;
}

// A name declared again in another block is `x#1` inside the compiler, so each declaration has its own.
// Messages show it as written.
pub const renamed_mark = '#';

// What an `Allocator` refers to, which it holds like a reference field: `a.#`. Messages show `a`.
pub const allocator_state = "#";

pub fn write_shown(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const digit_after = i + 1 < text.len and std.ascii.isDigit(text[i + 1]);
        // `x#1` is `x`
        if (text[i] == renamed_mark and i > 0 and (std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '_') and digit_after) {
            while (i + 1 < text.len and std.ascii.isDigit(text[i + 1])) i += 1;
            continue;
        }
        // `a.#` is `a`
        if (text[i] == '.' and i + 1 < text.len and text[i + 1] == renamed_mark and !(i + 2 < text.len and std.ascii.isDigit(text[i + 2]))) {
            i += 1;
            continue;
        }
        try w.writeByte(text[i]);
    }
}

// Like Zig's `std.mem.Allocator`; `main` is given one
pub const allocator_type = "Allocator";

// Until there are generics, `alloc.create(Bar)` and `alloc.destroy(p)` get a signature for each type,
// and `alloc.alloc(i64, n)`, `alloc.dupe(u8, s)` and `alloc.free(xs)` one for each item type
pub const Builtin = union(enum) {
    create: []const u8, // the type allocated
    destroy: []const u8,
    alloc: []const u8,
    dupe: []const u8,
    free: []const u8,
    realloc: []const u8,
    allocator: []const u8, // `Allocator.init(self)`: the type that allocates
    take: []const u8, // `xs.take(i)` in the standard library: the item type
    put: []const u8,
    load: []const u8, // `xs.load(at)` in `std.io.Channel`: an item from the runtime's memory
    store: []const u8, // `xs.store(channel, item)`: the runtime's memory for a copy of it
    start: []const u8, // `io.async(fetch, ...)`: the function the call runs
    concurrent: []const u8, // `io.concurrent(fetch, ...)`
    await_call: []const u8, // `f.await()` for a `std.io.Future(fetch)`
    cancel: []const u8,
    node: []const u8, // `b.add(pack, ...)` on a `std.Build`: the function the node calls
    resource: []const u8, // `b.resource(Db, ...)`: the type nodes share
};

pub const FnDecl = struct {
    name: []const u8,
    params: []const Param = &.{},
    returns: []const Effect = &.{},
    effects: []const Effect = &.{},
    body: ?[]const Stmt = &.{},
    locals: []const Local = &.{},
    uses: []const Use = &.{},
    used_at: []const Place = &.{}, // the statement each of them is in
    captures: []const Captured = &.{}, // every capture: `i` of a range, an item, or what `if (maybe) |p|` holds
    builtin: ?Builtin = null,
    link_name: ?[]const u8 = null, // an extern's name as C knows it, whichever file declares it
    made: bool = false, // a copy for type arguments, whose call effects are worked out
    sends: bool = false, // it, or what it calls, sends to a channel
    receives: bool = false,
    starts: bool = false, // calls it started can still be running when it fails
    futures: bool = false, // it's given or gives a `std.io.Future`, or something that can hold one
    recurses: bool = false, // it suspends, and what it calls can call it again
    module: []const u8 = "", // the file that declares it, as `std.io`
    place: ?Place = null, // its name, or for one the compiler made, what first needed it
    spans: ?*const Spans = null, // where the expressions in it are

    // `of`: null for a range
    pub const Captured = struct { name: []const u8, kind: Arg.Kind = .value, of: ?Expr = null, unwraps: bool = false };

    // Where `local` is declared: its name
    pub fn place_of(f: FnDecl, local: Local) ?Place {
        const p = f.place orelse return null;
        const len = std.mem.findScalar(u8, local.name, renamed_mark) orelse local.name.len;
        return .{ .path = p.path, .src = p.src, .start = local.at, .end = local.at + @as(u32, @intCast(len)) };
    }

    pub fn declared(f: FnDecl, name: []const u8) ?Place {
        for (f.locals) |local| if (std.mem.eql(u8, local.name, name)) return f.place_of(local);
        return null;
    }

    pub fn has_call_effect(f: FnDecl, name: []const u8) bool {
        for (f.effects) |e| {
            if (std.mem.eql(u8, e.name, name)) return true;
        }
        return false;
    }

    pub fn can_fail(f: FnDecl) bool {
        return f.has_call_effect("fails") or f.is_irrevocable();
    }

    // Irrevocable changes are changes to the outside world, so `irrevocable` implies `io`
    pub fn does_io(f: FnDecl) bool {
        return f.has_call_effect("io") or f.is_irrevocable();
    }

    pub fn is_irrevocable(f: FnDecl) bool {
        return f.has_call_effect("irrevocable");
    }

    // `-> void: effect<log>` defines the effect `log`, and `-> void: [effect, io]` one named after the
    // function. A definition only exists at compile time.
    pub fn defines(f: FnDecl) ?[]const u8 {
        for (f.effects) |e| {
            if (!std.mem.eql(u8, e.name, "effect")) continue;
            return if (e.args.len > 0) e.args[0] else f.name;
        }
        return null;
    }

    // `-> void: effect<spreads<db>>` defines an effect of calls, which spreads to their callers
    pub fn spreads(f: FnDecl) bool {
        for (f.effects) |e| {
            if (std.mem.eql(u8, e.name, "effect") and e.args.len >= 2 and std.mem.eql(u8, e.args[1], "spreads")) return true;
        }
        return false;
    }

    // `-> void: effect<spreads<allocates>, commutes>`: calls that only share it may run at the same time
    pub fn commutes(f: FnDecl) bool {
        for (f.effects) |e| {
            if (std.mem.eql(u8, e.name, "effect") and e.args.len == 3 and std.mem.eql(u8, e.args[2], "commutes")) return true;
        }
        return false;
    }

    // `fn audited(n: i64) -> void: effect<audit>`, with no `symbol<...>` to put it on, defines an effect
    // a call promises to do
    pub fn promises(f: FnDecl) bool {
        if (f.defines() == null or f.spreads()) return false;
        for (f.params) |p| for (p.effects) |e| {
            if (std.mem.eql(u8, e.name, "symbol")) return false;
        };
        return true;
    }

    pub fn on_calls(f: FnDecl) bool {
        return f.spreads() or f.promises();
    }

    // `-> void: Lock<unlocked -> locked>` defines a way for a value to go from one state to another
    pub fn transition(f: FnDecl) ?Effect {
        for (f.effects) |e| {
            if (e.args.len == 1 and std.mem.indexOf(u8, e.args[0], " -> ") != null) return e;
        }
        return null;
    }

    // Definitions of effects and transitions are read by the systems, and never run
    pub fn compile_time(f: FnDecl) bool {
        return f.defines() != null or f.transition() != null;
    }

    pub fn snapshots(f: FnDecl) bool {
        return f.has_call_effect("snapshot");
    }

    // `[io, staged]`: what it does to the outside world is held back until nothing can undo it
    pub fn is_staged(f: FnDecl) bool {
        return f.has_call_effect("staged");
    }

    // `[io, undo<remove>]`: what puts the outside world back after a call that succeeded
    pub fn undo(f: FnDecl) ?[]const u8 {
        for (f.effects) |e| {
            if (std.mem.eql(u8, e.name, "undo") and e.args.len == 1) return e.args[0];
        }
        return null;
    }

    // `suspends`: it may wait, and while it does, its thread runs other work
    pub fn suspends(f: FnDecl) bool {
        return f.has_call_effect("suspends");
    }
};

// The integer types, as in Zig. The C ones are sized as C has them on x86-64 Linux, the only target
// for now, so a `c_long` is 64 bits.
pub const Int = struct {
    bits: u16,
    signed: bool,

    // The bits that hold its magnitude
    pub fn magnitude_bits(i: Int) u16 {
        return if (i.signed) i.bits - 1 else i.bits;
    }

    // Past what an `i128` holds these are an `i128`'s own bounds, as no literal is bigger
    pub fn min(i: Int) i128 {
        if (!i.signed) return 0;
        if (i.bits > 127) return std.math.minInt(i128);
        return -(@as(i128, 1) << @intCast(i.bits - 1));
    }

    pub fn max(i: Int) i128 {
        if (i.magnitude_bits() >= 127) return std.math.maxInt(i128);
        return (@as(i128, 1) << @intCast(i.magnitude_bits())) - 1;
    }

    // Rounded toward zero, a float fits when it's past `low` and below `high`. One below the lowest is
    // an `f64` only while it's under 2^53, so past that the lowest itself is the bound, and fits.
    pub fn float_bounds(i: Int) struct { low: f64, inclusive: bool, high: f64 } {
        const top = std.math.ldexp(@as(f64, 1.0), i.magnitude_bits());
        if (!i.signed) return .{ .low = -1, .inclusive = false, .high = top };
        const exact = i.bits <= 53;
        return .{ .low = if (exact) -top - 1 else -top, .inclusive = !exact, .high = top };
    }
};

// `1_000`, `0xff`, `0o17`, `0b1010`: what an integer literal is, as Zig reads it
pub fn integer_value(comptime T: type, written: []const u8) ?T {
    return std.fmt.parseInt(T, written, 0) catch null;
}

// `u3` and `i17` as well as these: as in Zig, an integer can have any number of bits up to 65535
pub const int_types = struct {
    pub fn get(name: []const u8) ?Int {
        if (named.get(name)) |n| return n;
        if (name.len < 2 or (name[0] != 'u' and name[0] != 'i')) return null;
        const digits = name[1..];
        if (digits[0] == '0') return null;
        for (digits) |d| if (!std.ascii.isDigit(d)) return null;
        const bits = std.fmt.parseInt(u16, digits, 10) catch return null;
        return .{ .bits = bits, .signed = name[0] == 'i' };
    }

    pub fn has(name: []const u8) bool {
        return get(name) != null;
    }
};

const named = std.StaticStringMap(Int).initComptime(.{
    .{ "i64", Int{ .bits = 64, .signed = true } },
    .{ "u8", Int{ .bits = 8, .signed = false } },
    .{ "isize", Int{ .bits = 64, .signed = true } },
    .{ "usize", Int{ .bits = 64, .signed = false } },
    .{ "c_char", Int{ .bits = 8, .signed = true } },
    .{ "c_short", Int{ .bits = 16, .signed = true } },
    .{ "c_ushort", Int{ .bits = 16, .signed = false } },
    .{ "c_int", Int{ .bits = 32, .signed = true } },
    .{ "c_uint", Int{ .bits = 32, .signed = false } },
    .{ "c_long", Int{ .bits = 64, .signed = true } },
    .{ "c_ulong", Int{ .bits = 64, .signed = false } },
    .{ "c_longlong", Int{ .bits = 64, .signed = true } },
    .{ "c_ulonglong", Int{ .bits = 64, .signed = false } },
});

// `run: &mut Build.Run`, which the build gives a node's function itself
pub fn takes_run(p: Param) bool {
    for (p.effects) |e| {
        if ((std.mem.eql(u8, e.name, "refmut") or std.mem.eql(u8, e.name, "ref")) and std.mem.eql(u8, e.args[0], "std.Build.Run")) return true;
    }
    return false;
}

// `db: &mut Db`: a node is lent what's in a `Resource(Db)`
pub fn shared_type(p: Param) ?[]const u8 {
    for (p.effects) |e| {
        if ((std.mem.eql(u8, e.name, "refmut") or std.mem.eql(u8, e.name, "ref")) and !std.mem.startsWith(u8, e.args[0], "[]")) return e.args[0];
    }
    return null;
}

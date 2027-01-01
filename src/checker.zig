const std = @import("std");
const syntax = @import("syntax.zig");
const states = @import("states.zig");
const io = @import("io.zig");
const errors = @import("errors.zig");
const types = @import("types.zig");
const defined_effects = @import("effects.zig");
const defined_states = @import("machines.zig");
const assigned = @import("assigned.zig");
const variants = @import("variants.zig");
const defined_calls = @import("calls.zig");

pub const Diagnostic = @import("report.zig").Diagnostic;
const Allocator = std.mem.Allocator;
const Effect = syntax.Effect;
const Param = syntax.Param;
const Arg = syntax.Arg;
const Call = syntax.Call;
const Stmt = syntax.Stmt;
const FnDecl = syntax.FnDecl;
const StructDecl = syntax.StructDecl;
const StateSet = states.StateSet;

const future_type = "std.io.Future(";
// What a started call is given for `n`, and what that holds, is borrowed by its future as if by fields
// with these names, which can't be written
const lent_field = ".lent#";
const held_field = ".held#";
const changed_field = ".changed#"; // either, with `&mut`

// The part of `x` that names one of those fields
fn future_field(x: []const u8) ?[]const u8 {
    for ([_][]const u8{ lent_field, held_field, changed_field }) |field| {
        if (std.mem.find(u8, x, field)) |i| return x[i..];
    }
    return null;
}

const Env = struct {
    states: States = .empty,
    // `c: own<Bar> = b;` links `c` to `b`: they hold one value, so one consume pays for both
    shares: []const Link = &.{},
    rebinding: ?Rebinding = null,

    const States = std.array_hash_map.String(StateSet);
    const empty: Env = .{};

    fn get(e: Env, x: []const u8) ?StateSet {
        return e.states.get(x);
    }

    fn contains(e: Env, x: []const u8) bool {
        return e.states.contains(x);
    }

    fn keys(e: Env) []const []const u8 {
        return e.states.keys();
    }

    fn count(e: Env) usize {
        return e.states.count();
    }

    fn iterator(e: *const Env) States.Iterator {
        return e.states.iterator();
    }

    fn put(e: *Env, arena: Allocator, x: []const u8, s: StateSet) Allocator.Error!void {
        try e.states.put(arena, x, s);
    }

    fn drop(e: *Env, x: []const u8) void {
        _ = e.states.orderedRemove(x);
    }

    fn clone(e: Env, arena: Allocator) Allocator.Error!Env {
        return .{
            .states = try e.states.clone(arena),
            .shares = e.shares,
            .rebinding = e.rebinding,
        };
    }

    fn share(e: *Env, arena: Allocator, link: Link) Allocator.Error!void {
        for (e.shares) |other| {
            if (other.same(link)) return;
        }
        e.shares = try std.mem.concat(arena, Link, &.{ e.shares, &.{link} });
    }

    fn unshare(e: *Env, arena: Allocator, x: []const u8) Allocator.Error!void {
        var kept: std.ArrayList(Link) = .empty;
        for (e.shares) |link| {
            if (!link.has(x)) try kept.append(arena, link);
        }
        e.shares = kept.items;
    }

    fn same_shares(a: Env, b: Env) bool {
        if (a.shares.len != b.shares.len) return false;
        for (a.shares) |link| {
            for (b.shares) |other| {
                if (link.same(other)) break;
            } else return false;
        }
        return true;
    }
};

const Paths = []const Env;

// `fresh`: it points to new memory, like what an arena's allocator hands out, which it borrows only so
// it doesn't outlive the arena; writing through it changes nothing else
const LocalRef = struct { kind: Arg.Kind, targets: []const []const u8, fresh: bool = false };

const LocalRefs = std.array_hash_map.String(LocalRef);

const Rebinding = struct { name: []const u8, keeps: bool };

const LoopExits = struct {
    breaks: Paths = &.{},
    continues: Paths = &.{},
    takes: []const []const u8 = &.{},
    // What's borrowed there
    break_refs: LocalRefs = .empty,
    continue_refs: LocalRefs = .empty,
};

const Link = struct {
    name: []const u8,
    source: []const u8,

    fn has(l: Link, x: []const u8) bool {
        return std.mem.eql(u8, l.name, x) or std.mem.eql(u8, l.source, x);
    }

    fn same(a: Link, b: Link) bool {
        return a.has(b.name) and a.has(b.source);
    }
};

fn find_effect(effects: []const Effect, name: []const u8) ?Effect {
    for (effects) |e| {
        if (std.mem.eql(u8, e.name, name)) return e;
    }
    return null;
}

fn computed(name: []const u8) bool {
    return std.mem.indexOfScalar(u8, name, '(') == null and std.mem.indexOfAny(u8, name, " +-/%<>=!|") != null;
}

fn has_effect(effects: []const Effect, name: []const u8) bool {
    return find_effect(effects, name) != null;
}

fn ownership(p: Param) ?[]const u8 {
    if (has_effect(p.effects, "frees")) return "frees";
    if (has_effect(p.effects, "moves")) return "moves";
    if (has_effect(p.effects, "keeps")) return "keeps";
    return null;
}

fn is_under(k: []const u8, x: []const u8) bool {
    if (std.mem.eql(u8, k, x)) return true;
    // What `files.pop()` gives is a value of its own, not part of `files`
    return k.len > x.len and std.mem.startsWith(u8, k, x) and (k[x.len] == '.' or k[x.len] == '[') and
        std.mem.indexOfScalar(u8, k[x.len..], '(') == null;
}

fn has_items(x: []const u8) bool {
    return std.mem.find(u8, x, "[]") != null;
}

fn overlaps(a: []const u8, b: []const u8) bool {
    return is_under(a, b) or is_under(b, a);
}

fn root(x: []const u8) []const u8 {
    if (x.len == 0 or x[0] == '.') return x;
    for (x) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "_.[]*#", ch) == null) return x;
    }
    return x[0 .. std.mem.indexOfAny(u8, x, ".[") orelse x.len];
}

fn param_kind(p: Param) Arg.Kind {
    if (has_effect(p.effects, "ref") or has_effect(p.effects, "static")) return .ref;
    if (has_effect(p.effects, "refmut")) return .ref_mut;
    return .value;
}

fn is_c_pointer(p: Param) bool {
    for (p.effects) |e| if (std.mem.startsWith(u8, e.name, "[*c]")) return true;
    return false;
}

fn why_passed(p: Param, owned: bool) []const u8 {
    if (has_effect(p.effects, "ref")) return "only reads it";
    if (has_effect(p.effects, "refmut")) return "may change it";
    if (owned) return "takes ownership of it";
    return "takes it by value";
}

fn return_kind(f: *const FnDecl) ?Arg.Kind {
    if (has_effect(f.returns, "ref") or has_effect(f.returns, "static")) return .ref;
    if (has_effect(f.returns, "refmut")) return .ref_mut;
    return null;
}

// What a returned reference may borrow from: `from<list>` is `list`, and `out<list>` what it holds
const Lender = struct { param: usize, held: bool };

fn lenders(arena: Allocator, f: *const FnDecl) Allocator.Error![]const Lender {
    var out: std.ArrayList(Lender) = .empty;
    for (f.returns) |e| if (lends(e)) for (e.args) |name| {
        for (f.params, 0..) |p, i| {
            if (std.mem.eql(u8, p.name, name)) try out.append(arena, .{ .param = i, .held = std.mem.eql(u8, e.name, "out") });
        }
    };
    return out.items;
}

fn lends(e: Effect) bool {
    return std.mem.eql(u8, e.name, "from") or std.mem.eql(u8, e.name, "out");
}

fn ref_text(kind: Arg.Kind) []const u8 {
    return if (kind == .ref_mut) "&mut" else "&";
}

fn fitting_effect(s: StateSet) ?[]const u8 {
    if (s.is_exactly(.live)) return "keeps";
    if (s.is_exactly(.freed)) return "frees";
    if (s.is_exactly(.moved)) return "moves";
    return null;
}

pub fn check_program(arena: Allocator, structs: []const StructDecl, machines: []const syntax.Machine, written: []const FnDecl) Allocator.Error![]Diagnostic {
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    const fns = try defined_calls.work_out(arena, structs, written);
    try types.check(arena, structs, machines, fns, &diagnostics);
    for (fns) |*f| {
        // A definition never runs; the effects and states systems read it
        if (f.compile_time()) continue;
        var c: Checker = .{
            .arena = arena,
            .structs = structs,
            .fns = fns,
            .self = f,
            .diagnostics = &diagnostics,
        };
        try c.check_signature();
        try c.check_into();
        try io.check_staged(arena, f, &diagnostics);
        try io.check_waits(arena, f, &diagnostics);
        if (f.body != null) {
            try c.check_fn();
            try io.check(arena, fns, f, &diagnostics);
        }
    }
    try errors.check(arena, fns, &diagnostics);
    try defined_effects.check(arena, structs, fns, &diagnostics);
    try defined_states.check(arena, structs, machines, fns, &diagnostics);
    try defined_calls.check(arena, structs, fns, &diagnostics);
    try assigned.check(arena, fns, &diagnostics);
    try variants.check(arena, structs, fns, &diagnostics);
    for (diagnostics.items) |*d| if (d.place == null) {
        d.place = place_of(d.where, structs, machines, fns);
    };
    std.mem.sort(Diagnostic, diagnostics.items, {}, comes_before);
    return diagnostics.items;
}

// By file and then position, whichever system found it
fn comes_before(_: void, a: Diagnostic, b: Diagnostic) bool {
    const x = a.place orelse return false;
    const y = b.place orelse return true;
    return switch (std.mem.order(u8, x.path, y.path)) {
        .lt => true,
        .gt => false,
        .eq => x.start < y.start,
    };
}

// Where what's called `fn main`, `struct Bar` or `states Conn` is declared
fn place_of(where: []const u8, structs: []const StructDecl, machines: []const syntax.Machine, fns: []const FnDecl) ?syntax.Place {
    const kind, const name = std.mem.cutScalar(u8, where, ' ') orelse return null;
    if (std.mem.eql(u8, kind, "fn")) for (fns) |f| if (std.mem.eql(u8, f.name, name)) return f.place;
    if (std.mem.eql(u8, kind, "struct")) for (structs) |st| if (std.mem.eql(u8, st.name, name)) return st.place;
    if (std.mem.eql(u8, kind, "states")) for (machines) |m| if (std.mem.eql(u8, m.name, name)) return m.place;
    return null;
}

const Checker = struct {
    arena: Allocator,
    structs: []const StructDecl,
    fns: []const FnDecl,
    self: *const FnDecl,
    place: ?syntax.Place = null, // the statement being checked
    diagnostics: *std.ArrayList(Diagnostic),
    local_refs: LocalRefs = .empty,
    unwritten: std.array_hash_map.String([]const Effect) = .empty, // what captures and calls give, by name
    here: Paths = &.{}, // every path reaching the statement being checked
    remaining: std.ArrayList([]const Stmt) = .empty, // per enclosing block, from the statement being checked on
    muted: bool = false, // while a loop's passes are repeated to find its fixpoint
    loops: std.ArrayList(LoopExits) = .empty,

    fn print(c: *Checker, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(c.arena, fmt, args);
    }

    fn report(c: *Checker, message: []const u8, help: ?[]const u8) Allocator.Error!void {
        try c.report_at(c.place, message, help);
    }

    fn report_at(c: *Checker, place: ?syntax.Place, message: []const u8, help: ?[]const u8) Allocator.Error!void {
        if (c.muted) return;
        const where = try c.print("fn {s}", .{c.self.name});
        for (c.diagnostics.items) |d| {
            if (std.mem.eql(u8, d.where, where) and std.mem.eql(u8, d.message, message)) return;
        }
        try c.diagnostics.append(c.arena, .{
            .where = where,
            .place = place,
            .message = message,
            .help = help,
        });
    }

    fn find_fn(c: *Checker, name: []const u8) ?*const FnDecl {
        for (c.fns) |*f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }

    fn check_return(c: *Checker, before: Env, x: []const u8) Allocator.Error!void {
        var env = try before.clone(c.arena);
        const f = c.self;
        if (c.ref_name(x)) |r| {
            if (std.mem.eql(u8, r, x)) try c.check_returned_ref(x, c.ref_kind(x).?) else try c.check_read_through(x, r);
        } else {
            // A value with nothing owned in it is a copy, which the type system has already checked
            const owned = (try c.keys(env, x, false)).len > 0;
            if (owned and !try c.gives(f)) {
                try c.report(
                    try c.print("`return {s}` gives away `{s}`, but `{s}` doesn't return an owned value", .{ x, x, f.name }),
                    "declare an owned return, e.g. `-> own<Bar>`",
                );
            }
            try c.require_live(env, x, "returning it");
            if (owned and !try c.one_item(x)) try c.consume(&env, x, .moved);
            try c.check_returned_refs(x);
        }
        try c.check_success_exit(env);
    }

    // What's in a returned value may be borrowed only from what the return names
    fn check_returned_refs(c: *Checker, x: []const u8) Allocator.Error!void {
        const f = c.self;
        const from = try lenders(c.arena, f);
        // The signature already says so when there's always one
        if (from.len == 0 and try c.returns_ref()) return;
        for (try c.refs_under(x)) |k| {
            const held = try c.held_by(k);
            if (held.len == 0 or c.lasts(k) or try c.is_lent(k)) continue;
            const place = short_name(k);
            const names = try c.lender_names();
            if (std.mem.eql(u8, k[@min(x.len + 1, k.len)..], syntax.allocator_state)) {
                try c.report(
                    try c.print("the returned allocator doesn't borrow from {s}, but `{s}` returns one from {s}", .{ names, f.name, names }),
                    null,
                );
            } else if (from.len > 0) {
                const what = if (place.len > x.len) place[x.len + 1 ..] else x;
                try c.report(try c.print(
                    "the returned `{s}` doesn't borrow from {s}, but `{s}` returns a reference from {s}",
                    .{ what, names, f.name, names },
                ), null);
            } else {
                const lender = short_name(held[0]);
                try c.report(
                    if (place.len > x.len)
                        try c.print("`{s}` returns `{s}`, where `{s}` borrows `{s}`, but doesn't say so", .{ f.name, x, place, lender })
                    else
                        try c.print("`{s}` returns `{s}`, which borrows `{s}`, but doesn't say so", .{ f.name, x, lender }),
                    if (is_param(f, root(lender)))
                        "name the parameter it borrows from: `from<list>`, or `out<list>` for what `list` holds"
                    else
                        try c.print("`{s}` is gone once `{s}` returns, so nothing returned can borrow it", .{ root(lender), f.name }),
                );
            }
        }
    }

    fn check_returned_ref(c: *Checker, x: []const u8, held: Arg.Kind) Allocator.Error!void {
        const f = c.self;
        const want = return_kind(f) orelse {
            return c.report(try c.print("`{s}` is a reference, but `{s}` doesn't return one", .{ x, f.name }), null);
        };
        if (held != want) {
            try c.report(
                try c.print("`{s}` returns `{s}`, but `{s}` is a `{s}` reference", .{ f.name, ref_text(want), x, ref_text(held) }),
                if (want == .ref) "borrow it with `&` first" else null,
            );
        }
        try c.check_borrows_from(x, x);
    }

    fn check_read_through(c: *Checker, x: []const u8, r: []const u8) Allocator.Error!void {
        const f = c.self;
        if (try c.gives(f)) {
            return c.report(try c.print("`{s}` is only borrowed through `{s}`, so it can't be given away", .{ x, r }), null);
        }
        const effects = try c.effects_of(x) orelse return;
        const fields = try c.ref_fields(effects, x);
        // Through a `&`, a `&mut` can only be read as a `&`
        for (fields) |field| if (field.kind == .ref_mut and c.ref_kind(r) == .ref) try c.report(
            try c.print("`{s}` is a `&mut` read through `{s}`, which is only `&`", .{ field.path, r }),
            try c.make_mut_help(r),
        );
        for (fields) |field| try c.check_borrows_from(field.path, r);
    }

    fn check_borrows_from(c: *Checker, x: []const u8, r: []const u8) Allocator.Error!void {
        const f = c.self;
        const from = try lenders(c.arena, f);
        if (from.len == 0 or c.lasts(r) or try c.is_lent(x)) return;
        const names = try c.lender_names();
        const only_held = for (from) |l| {
            if (!l.held) break false;
        } else true;
        try c.report(
            if (only_held)
                try c.print("`{s}` isn't something {s} holds, but `{s}` returns what {s} holds", .{ x, names, f.name, names })
            else
                try c.print("`{s}` doesn't borrow from {s}, but `{s}` returns a reference from {s}", .{ x, names, f.name, names }),
            null,
        );
    }

    // Whether everything the reference at `x` may point at is lent by a parameter the return names
    fn is_lent(c: *Checker, x: []const u8) Allocator.Error!bool {
        const from = try lenders(c.arena, c.self);
        for (try c.held_by(x)) |t| {
            for (from) |l| {
                if (try c.traced(&.{t}, c.self.params[l.param].name, l.held)) break;
            } else return false;
        }
        return true;
    }

    fn lender_names(c: *Checker) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (try lenders(c.arena, c.self), 0..) |l, i| {
            try out.print(c.arena, "{s}`{s}`", .{ if (i > 0) " or " else "", c.self.params[l.param].name });
        }
        return out.items;
    }

    fn check_signature(c: *Checker) Allocator.Error!void {
        const f = c.self;
        // What `await` gives borrows as the function started says
        if (f.builtin) |b| if (b == .await_call or b == .cancel) return;
        const refs = try c.ref_fields(f.returns, "result");
        if (refs.len == 0) return;
        var kind: Arg.Kind = .ref;
        for (refs) |r| {
            if (r.kind == .ref_mut) kind = .ref_mut;
        }
        const help = "name the reference parameter it borrows from, e.g. `-> [&Item, from<list>]`";
        for (f.returns) |e| {
            if (lends(e)) break;
        } else {
            // What a list's items or a pointer that may be null borrow, if anything, is seen where it's returned
            if (f.builtin != null or (f.body != null and !try c.returns_ref())) return;
            if (has_effect(f.returns, syntax.allocator_type)) return c.report(
                try c.print("`{s}` returns an allocator, which refers to what allocates, but doesn't say what it borrows from", .{f.name}),
                "name the reference parameter it borrows from, or return `static<Allocator>` for one that's there for the whole run",
            );
            const what = if (return_kind(f) != null) "a reference" else "a struct holding a reference";
            return c.report(try c.print("`{s}` returns {s} but doesn't say what it borrows from", .{ f.name, what }), help);
        }
        for (f.returns) |e| if (lends(e)) for (e.args) |name| {
            if (!is_param(f, name)) return c.report(
                try c.print("`{s}<{s}>` names no parameter of `{s}`", .{ e.name, name, f.name }),
                help,
            );
        };
        for (try lenders(c.arena, f)) |lender| if (!lender.held) {
            const p = f.params[lender.param];
            switch (param_kind(p)) {
                // A value that holds references, like an allocator, lends what they borrow
                .value => if ((try c.ref_fields(p.effects, p.name)).len == 0) try c.report(
                    try c.print("`from<{s}>` must name a reference parameter, but `{s}` is passed by value", .{ p.name, p.name }),
                    "a returned reference can only borrow from what the caller lent",
                ),
                .ref => if (kind == .ref_mut) try c.report(
                    try c.print("`{s}` returns `&mut` from `{s}`, which is only borrowed with `&`", .{ f.name, p.name }),
                    try c.print("make `{s}` a `&mut` parameter, or return `&`", .{p.name}),
                ),
                .ref_mut => {},
            }
        };
    }

    // Whether what this returns always has a reference in it: a list may be empty, and a `?&Node` null
    fn returns_ref(c: *Checker) Allocator.Error!bool {
        for (try c.ref_fields(c.self.returns, "result")) |r| if (!r.maybe) return true;
        return false;
    }

    fn check_into(c: *Checker) Allocator.Error!void {
        const f = c.self;
        for (f.params) |p| {
            const into = find_effect(p.effects, "into") orelse continue;
            for (into.args) |name| if (!is_param(f, name)) try c.report(
                try c.print("`into<{s}>` names no parameter of `{s}`", .{ name, f.name }),
                "name the parameter it's kept in, e.g. `item: [&Item, into<list>]`",
            );
        }
    }

    fn check_fn(c: *Checker) Allocator.Error!void {
        var env: Env = .empty;
        for (c.self.params) |p| {
            const owned = try c.leaves(p.effects, p.name);
            for (owned) |k| try env.put(c.arena, k, .just(.live));
            if (owned.len > 0) try c.not_held(&env, p.effects, p.name);
        }
        const at_end = try c.check_block(try c.one(env), c.self.body.?);
        if (at_end.len == 0) return;
        if (try c.returns_value(c.self)) {
            try c.report(
                try c.print("`{s}` can reach its end without returning a value", .{c.self.name}),
                "end every path with `return`",
            );
        }
        for (at_end) |e| try c.check_success_exit(e);
    }

    fn check_block(c: *Checker, start: Paths, stmts: []const Stmt) Allocator.Error!Paths {
        var paths: Paths = &.{};
        for (start) |env| paths = try c.merge(paths, try c.one(try env.clone(c.arena)));
        const outer = c.here;
        defer c.here = outer;
        const place = c.place;
        defer c.place = place;
        for (stmts, 0..) |s, i| {
            if (paths.len == 0) break;
            try c.remaining.append(c.arena, stmts[i..]);
            defer _ = c.remaining.pop();
            c.here = paths;
            var next: Paths = &.{};
            for (paths) |env| next = try c.merge(next, try c.check_stmt(env, s));
            paths = next;
        }
        return paths;
    }

    fn one(c: *Checker, env: Env) Allocator.Error!Paths {
        return c.arena.dupe(Env, &.{env});
    }

    fn check_stmt(c: *Checker, before: Env, s: Stmt) Allocator.Error!Paths {
        var env = before;
        switch (s) {
            .at => |p| c.place = p,
            // Untracked names, like an i64 local, have nothing to check
            .read => |x| {
                try c.check_loans(x, false, try c.print("read `{s}`", .{root(x)}));
                if (c.ref_kind(x) == null) try c.require_live(env, x, "reading it");
            },
            .write => |x| try c.check_write(&env, x),
            // Once every item is written, owned items are Live, and others are no longer tracked
            .fill => |x| {
                const items = try c.print("{s}[]", .{x});
                if (env.get(items) != null and (try c.leaves(try c.effects_of(items) orelse &.{}, items)).len > 0) {
                    try env.put(c.arena, items, .just(.live));
                } else env.drop(items);
            },
            // For the effects system; what an expression reads is in the statements around it
            .choose => {},
            .evaluate => |e| if (e.declares) if (e.into) |x| try c.check_given_again(x),
            // The assigned system makes sure it's given a value before it's used
            .undefined => {},
            .share => |sh| try c.check_share(&env, sh, "reading it"),
            // On the path where `maybe` holds a value, whatever it may own is there, and `p` gets it or
            // borrows it
            .unwrap => |u| {
                for (try c.keys(env, u.source, false)) |k| {
                    var state = env.get(k).?;
                    if (state.set.contains(.null)) {
                        state.set.remove(.null);
                        state.set.insert(.live);
                    }
                    try env.put(c.arena, k, state);
                }
                if (u.kind == .value) {
                    try c.check_share(&env, .{ .name = u.name, .source = u.source }, "unwrapping it");
                    try c.check_given_again(u.name);
                } else {
                    try c.name_type(u.name, try c.lent_type(try c.effects_of(u.source), u.kind));
                    try c.check_borrow(&env, .{ .ref = u.name, .target = u.source, .exclusive = u.kind == .ref_mut });
                }
            },
            // On the path where `x` is null, nothing in it needs consuming
            .none => |x| {
                c.end_loans(x);
                if ((try c.keys(env, x, false)).len > 0) {
                    try c.consume(&env, x, .null);
                } else if (try c.effects_of(x)) |effects| for (try c.leaves(effects, x)) |k| {
                    try env.put(c.arena, k, .just(.null));
                };
            },
            // What the other variants would own isn't there; what the given one owns comes with it
            .variant => |v| if (try c.effects_of(v.path)) |effects| if (c.tagged_union(effects)) |st| for (st.fields) |f| {
                if (std.mem.eql(u8, f.name, v.name)) continue;
                for (try c.leaves(f.effects, try c.print(
                    "{s}.{s}",
                    .{ v.path, f.name },
                ))) |k| try env.put(
                    c.arena,
                    k,
                    .just(.null),
                );
            },
            // `f: ~File = .{ ... };` makes a new owned value; a struct that isn't `own` gets its owned
            // values from its fields
            .build => |x| if (try c.effects_of(x)) |effects| if (has_effect(effects, "own")) {
                try env.put(c.arena, x, .just(.live));
            },
            // Replacing a plain field of an owned value writes to it. Otherwise the old owned values under
            // `x` are let go, and the value given next takes their place.
            .reassign => |x| {
                // Inside a branch or a loop, the paths that skip this still hold what they did
                const keeps = c.remaining.items.len > 1;
                // A borrowed array's references are its owner's, who doesn't see what they're pointed at here
                if (std.mem.endsWith(u8, x, "[]") and c.kind_at(x) != null and !c.local_refs.contains(x)) {
                    if (is_param(c.self, root(x))) {
                        try c.check_write(&env, x[0 .. x.len - 2]);
                        env.rebinding = .{ .name = x, .keeps = true };
                        return c.one(env);
                    }
                    try c.report(
                        try c.print("the items of `{s}` are references it borrows, so they can't be pointed somewhere else", .{x[0 .. x.len - 2]}),
                        "only an array of references declared here can have its items pointed elsewhere",
                    );
                    return c.one(env);
                }
                if (c.ref_name(x)) |r| if (std.mem.eql(u8, r, x)) {
                    if (is_param(c.self, x)) try c.report(
                        try c.print("`{s}` is a parameter, so it can't be pointed somewhere else", .{x}),
                        "declare a local reference, and point that elsewhere",
                    );
                    env.rebinding = .{ .name = x, .keeps = keeps };
                    return c.one(env);
                };
                const plain = (try c.keys(env, x, false)).len == 0;
                // What a reference reaches is its owner's to free, so replacing it there would leak it. A
                // tagged union may hold nothing owned, which the variants system knows.
                if (c.ref_name(x)) |r| if (!std.mem.eql(u8, r, x)) if (try c.effects_of(x)) |effects| {
                    if (c.tagged_union(effects) == null and (try c.leaves(effects, x)).len > 0) try c.report(
                        try c.print("`{s}` is reached through `{s}`, which only borrows it, so replacing it would leak what it owns", .{ x, r }),
                        "what it owns is freed by its owner, who can give it a new value",
                    );
                };
                if (c.ref_kind(x) != null or (plain and owned_around(env, x) != null)) return c.check_write_then(env, x);
                try c.check_loans(x, true, try c.print("replace `{s}`", .{root(x)}));
                for (try c.keys(env, x, false)) |k| {
                    // Unless a sharer still holds the old value, nothing could consume it
                    if (env.get(k).?.set.contains(.live) and !try c.other_holder(env, k, null)) {
                        try c.report(
                            try c.print("`{s}` is replaced while it may still be Live, so its old value leaks", .{k}),
                            try c.print("free `{s}` before giving it a new value", .{k}),
                        );
                    }
                    try env.unshare(c.arena, k);
                }
                env.rebinding = .{ .name = x, .keeps = keeps };
            },
            .call => |call| return c.check_call(env, call, null),
            .let_call => |let| return c.check_call(env, let.call, let.name),
            .if_else => |branches| {
                const start = try c.one(env);
                const before_either = try c.local_refs.clone(c.arena);
                const then = try c.check_block(start, branches.then_body);
                const after_then = c.local_refs;
                c.local_refs = before_either;
                const otherwise = try c.check_block(start, branches.else_body);
                try c.join_refs(after_then);
                return c.merge(then, otherwise);
            },
            .ret => {
                if (try c.returns_value(c.self)) {
                    try c.report(try c.print("`return;` in `{s}`, which returns a value", .{c.self.name}), null);
                }
                try c.check_success_exit(env);
                return &.{};
            },
            .ret_value => |x| {
                try c.check_return(env, x);
                return &.{};
            },
            // `return null;` is the one computed value that can stand for an owned one
            .ret_computed => {
                if (try c.gives(c.self) and !has_effect(c.self.returns, "nullable")) {
                    try c.report(
                        try c.print("`{s}` returns an owned value, which can only be returned by name for now", .{c.self.name}),
                        "declare it first, then `return` it",
                    );
                }
                try c.check_success_exit(env);
                return &.{};
            },
            .ret_error => |name| {
                if (!c.self.can_fail()) {
                    try c.report(
                        try c.print("`return error.{s}` in a function that cannot fail", .{name}),
                        "mark its return with `!`, e.g. `-> !void`",
                    );
                }
                return &.{};
            },
            .ret_caught => |caught| {
                if (!c.self.can_fail()) {
                    try c.report(
                        try c.print("returning the error `{s}` failed with, in a function that cannot fail", .{caught.func}),
                        "mark its return with `!`, e.g. `-> !void`",
                    );
                }
                return &.{};
            },
            .borrow => |b| try c.check_borrow(&env, b),
            .capture => |cp| try c.check_capture(&env, cp),
            .loop => |l| return c.check_loop(env, l),
            .loop_break, .loop_continue => {
                const exits = &c.loops.items[c.loops.items.len - 1];
                if (s == .loop_break) for (exits.takes) |source| {
                    if ((try c.keys(env, try c.print("{s}[]", .{source}), false)).len == 0) continue;
                    try c.report(
                        try c.print("`break` leaves the rest of the items of `{s}` unconsumed", .{source}),
                        "a loop that takes owned items must run to the end",
                    );
                };
                const refs = if (s == .loop_break) &exits.break_refs else &exits.continue_refs;
                const now = try c.local_refs.clone(c.arena);
                try c.join_refs(refs.*);
                refs.* = c.local_refs;
                c.local_refs = now;
                const slot = if (s == .loop_break) &exits.breaks else &exits.continues;
                slot.* = try c.merge(slot.*, try c.one(env));
                return &.{};
            },
        }
        return c.one(env);
    }

    // Sharing is a read. Each owned value under the source is shared with the same place under the name;
    // a value with none, like a `Point`, is just copied.
    fn check_share(c: *Checker, env: *Env, sh: Stmt.Share, action: []const u8) Allocator.Error!void {
        // References given whole are reborrowed: `d: Cursor = c;` makes `d.list` borrow `c.list`
        c.forget_refs(env.*, sh.name);
        const refs = try c.refs_under(sh.source);
        const exclusive = try c.holds_mut(sh.source);
        try c.check_loans(sh.source, exclusive, try c.print("{s} `{s}`", .{ if (exclusive) "reborrow" else "read", root(sh.source) }));
        for (refs) |k| try c.copy_ref(env.*, sh.name, sh.source, k);
        try c.name_type(sh.name, try c.effects_of(sh.source));
        defer env.rebinding = null;
        if (c.ref_kind(sh.source) != null) {
            // What a reference reaches stays its owner's: `d: own<*Bytes> = h.data;` can't take it
            if (c.ref_name(sh.source)) |r| if (!std.mem.eql(u8, r, sh.source)) if (try c.effects_of(sh.name)) |effects| {
                if ((try c.leaves(effects, sh.name)).len > 0) try c.report(
                    try c.print(
                        "`{s}` is reached through `{s}`, which only borrows it, so what it owns can't be taken out",
                        .{ std.mem.trimEnd(u8, sh.source, ".*"), r },
                    ),
                    "borrow it instead, as `&` or with a `|&x|` capture",
                );
            };
            return;
        }
        try c.require_live(env.*, sh.source, action);
        // Given to what a reference reaches, it's that place's owner's now: `n.* = .{ .name = s };`
        if (c.ref_name(sh.name)) |r| if (!std.mem.eql(u8, r, sh.name)) {
            if ((try c.keys(env.*, sh.source, false)).len > 0 and !try c.one_item(sh.source)) try c.consume(env, sh.source, .moved);
            return;
        };
        for (try c.keys(env.*, sh.source, false)) |k| {
            // Undefined items are tracked to be written, not owned, so there's nothing to share
            if (env.get(k).?.set.contains(.undefined)) continue;
            const to = try c.print("{s}{s}", .{ sh.name, k[sh.source.len..] });
            try env.put(c.arena, to, env.get(k).?);
            // `.{ a, b }` gives both to `x[]`, which then holds them together
            try env.share(c.arena, .{ .name = to, .source = k });
        }
    }

    // A loop's next pass gives what it declares a new value, where a reference may still point at the last
    fn check_given_again(c: *Checker, x: []const u8) Allocator.Error!void {
        if (c.kind_at(x) != null) return;
        for (c.local_refs.keys()) |r| {
            if (is_under(r, x) or !try c.borrows_from(r, x) or !c.used_from_here(r)) continue;
            return c.report(
                try c.print("the next pass gives `{s}` a new value while `{s}` borrows it", .{ x, short_name(r) }),
                try c.print("`{s}` is used after the pass `{s}` is made in, so it must borrow something that lasts as long", .{ short_name(r), x }),
            );
        }
    }

    // `d: Cursor = c;` gives `d.list` what `k`, `c.list`, borrows
    fn copy_ref(c: *Checker, env: Env, to: []const u8, from: []const u8, k: []const u8) Allocator.Error!void {
        const kind = c.kind_of_ref(k).?;
        try c.bind_all(env, try c.print("{s}{s}", .{ to, k[from.len..] }), kind, if (kind == .ref) try c.held_by(k) else &.{k});
    }

    // What a capture or a call gives has no declaration to say what it is
    fn name_type(c: *Checker, name: []const u8, effects: ?[]const Effect) Allocator.Error!void {
        if (effects) |e| try c.unwritten.put(c.arena, name, e);
    }

    // What `|&item|` is, from what the item is
    fn lent_type(c: *Checker, of: ?[]const Effect, kind: Arg.Kind) Allocator.Error!?[]const Effect {
        const effects = of orelse return null;
        for (effects) |e| {
            const owned = std.mem.eql(u8, e.name, "own") and e.args.len == 1;
            if (!owned and !std.mem.startsWith(u8, e.name, "[") and !std.mem.startsWith(u8, e.name, "*")) {
                for (c.structs) |st| {
                    if (std.mem.eql(u8, st.name, e.name)) break;
                } else continue;
            }
            return try c.arena.dupe(Effect, &.{.{
                .name = if (kind == .ref_mut) "refmut" else "ref",
                .args = try c.arena.dupe([]const u8, &.{if (owned) e.args[0] else e.name}),
            }});
        }
        return null;
    }

    // Each pass, `|file|` takes the next item, and `|&item|` or `|&mut item|` lends it. Which item is
    // never known, so lending one lends all of them, and the items not taken yet wait for later passes.
    fn check_capture(c: *Checker, env: *Env, cp: Stmt.Capture) Allocator.Error!void {
        c.forget_refs(env.*, cp.name);
        const items = try c.print("{s}[]", .{cp.source});
        const of = try c.effects_of(items);
        try c.name_type(cp.name, if (cp.kind == .value) of else try c.lent_type(of, cp.kind));
        // `|r|` copies a reference, which points where the item does
        if (c.kind_at(items) != null) {
            if (cp.kind != .value) return c.report(
                try c.print("the items of `{s}` are references, so they're taken as they are", .{cp.source}),
                try c.print("write `|{s}|`", .{cp.name}),
            );
            const kind = c.ref_kind(items).?;
            return c.bind_all(env.*, cp.name, kind, if (kind == .ref) try c.held_by(items) else &.{items});
        }
        if (cp.kind == .value) {
            try c.check_loans(cp.source, false, try c.print("take the items of `{s}`", .{cp.source}));
            try c.require_live(env.*, items, try c.print("taking an item of `{s}`", .{cp.source}));
            const owned = try c.keys(env.*, items, false);
            if (owned.len == 0 and c.ref_kind(cp.source) != null) if (try c.effects_of(items)) |effects| {
                if ((try c.leaves(effects, "item")).len > 0) try c.report(
                    try c.print("can't take the items of `{s}`, which is only borrowed", .{cp.source}),
                    "lend them with `|&item|` or `|&mut item|`",
                );
            };
            for (owned) |k| try env.put(c.arena, try c.print("{s}{s}", .{ cp.name, k[items.len..] }), .just(.live));
            for (try c.refs_under(items)) |k| try c.copy_ref(env.*, cp.name, items, k);
            return c.check_given_again(cp.name);
        }
        const exclusive = cp.kind == .ref_mut;
        if (exclusive and c.ref_kind(cp.source) == .ref) {
            const r = c.ref_name(cp.source).?;
            try c.report(
                try c.print("can't lend the items of `{s}` with `&mut`, since `{s}` is only borrowed with `&`", .{ cp.source, r }),
                try c.make_mut_help(r),
            );
        }
        if (c.ref_kind(cp.source) == null) try c.require_live(env.*, cp.source, "lending its items");
        try c.check_loans(cp.source, exclusive, try c.print(
            "lend the items of `{s}` with `{s}`",
            .{ cp.source, if (exclusive) "&mut" else "&" },
        ));
        if (exclusive) try c.change(env, cp.source);
        try c.bind(env.*, cp.name, cp.kind, cp.source);
    }

    // Declaring `x` again, as each pass of a loop does, ends what its old references borrowed. Pointing
    // it elsewhere on only some paths doesn't: on the others it still points there.
    fn forget_refs(c: *Checker, env: Env, x: []const u8) void {
        if (rebinds(env, x)) |r| if (r.keeps) return;
        // Each item of `.{ &a, &b }` adds to what `x[]` may point at
        if (has_items(x)) return;
        var i: usize = 0;
        while (i < c.local_refs.count()) {
            if (is_under(c.local_refs.keys()[i], x)) c.local_refs.swapRemoveAt(i) else i += 1;
        }
    }

    // What's reached through a reference belongs to someone who doesn't see what's put there, so a
    // reference put there could outlive what it points at, unless it was held there already, or the
    // parameter it came with says `into<...>`
    fn check_kept_here(c: *Checker, name: []const u8, targets: []const []const u8) Allocator.Error!void {
        const owner = root(name);
        // What an expression gives is named by its text, and is nobody's yet
        if (owner.len == name.len) return;
        const end = std.mem.lastIndexOfAny(u8, name, ".[") orelse return;
        const kept = is_param(c.self, owner) and has_effect(try c.effects_of(owner) orelse &.{}, "keeps");
        const lent = c.ref_name(name[0..end]) orelse if (kept) owner else return;
        for (targets) |t| {
            if (try c.traced(&.{t}, owner, true)) continue;
            const given = for (c.self.params) |p| {
                const into = find_effect(p.effects, "into") orelse continue;
                if (contains(into.args, owner) and try c.traced(&.{t}, p.name, false)) break true;
            } else false;
            if (given) continue;
            const place = short_name(name);
            return c.report(
                if (std.mem.eql(u8, place, lent))
                    try c.print("`{s}` would keep `{s}`, but whoever lent `{s}` wouldn't know", .{ place, short_name(t), place })
                else
                    try c.print("`{s}` would borrow `{s}`, but it's reached through `{s}`, whose owner wouldn't know", .{ place, short_name(t), lent }),
                if (is_param(c.self, root(t)) and is_param(c.self, owner))
                    try c.print("say that `{s}` is kept there, with `into<{s}>` after its type", .{ root(t), owner })
                else
                    "return the reference, or what holds it, with `from<...>` instead",
            );
        }
    }

    fn bind(c: *Checker, env: Env, name: []const u8, kind: Arg.Kind, target: []const u8) Allocator.Error!void {
        return c.bind_all(env, name, kind, &.{target});
    }

    fn bind_all(c: *Checker, env: Env, name: []const u8, kind: Arg.Kind, targets: []const []const u8) Allocator.Error!void {
        try c.check_kept_here(name, targets);
        // What one item borrows is added to what the others do
        const adds = has_items(name) or if (rebinds(env, name)) |r| r.keeps else false;
        if (adds and c.local_refs.contains(name)) return c.add_targets(name, kind, targets);
        try c.local_refs.put(c.arena, name, .{
            .kind = kind,
            .targets = try c.arena.dupe([]const u8, targets),
        });
    }

    // After either of two paths, a reference may point at what it does after one or the other
    fn join_refs(c: *Checker, other: LocalRefs) Allocator.Error!void {
        var it = other.iterator();
        while (it.next()) |e| {
            const entry = try c.local_refs.getOrPut(c.arena, e.key_ptr.*);
            if (!entry.found_existing) entry.value_ptr.* = e.value_ptr.* else try c.add_targets(
                e.key_ptr.*,
                e.value_ptr.kind,
                e.value_ptr.targets,
            );
        }
    }

    fn add_targets(c: *Checker, name: []const u8, kind: Arg.Kind, targets: []const []const u8) Allocator.Error!void {
        const entry = try c.local_refs.getOrPut(c.arena, name);
        if (!entry.found_existing) entry.value_ptr.* = .{ .kind = kind, .targets = &.{} };
        entry.value_ptr.targets = try joined(c.arena, entry.value_ptr.targets, targets);
        if (kind == .ref_mut) entry.value_ptr.kind = .ref_mut;
    }

    // `into<holder>`: from here on, any reference `holder` has may be one of what's given. What a local
    // reference reaches is kept by what it borrows.
    fn keep_in(c: *Checker, holder: []const u8, a: Arg, p: Param, depth: usize) Allocator.Error!void {
        if (depth > c.local_refs.count() + 1) return;
        if (try c.behind(holder)) |places| {
            for (places) |place| try c.keep_in(place.path orelse place.within, a, p, depth + 1);
            return;
        }
        const x = try c.may_be_kept(a, p);
        for (try c.refs_behind(holder)) |r| {
            if (future_field(r.path)) |field| {
                const lent = try c.lent_for(field, a, p, false);
                if (lent.len == 0) continue;
                try c.check_kept_here(r.path, lent);
                try c.add_targets(r.path, r.kind, lent);
                continue;
            }
            const all = try joined(c.arena, x.itself, x.held);
            if (r.kind == .ref_mut and all.len > 0) {
                try c.check_kept_here(r.path, all);
                if (c.local_refs.contains(r.path)) try c.keep_in(r.path, a, p, depth + 1);
            }
            const kept = if (try c.may_point_into(r.path, x.type)) all else x.held;
            if (kept.len == 0) continue;
            try c.check_kept_here(r.path, kept);
            try c.add_targets(r.path, r.kind, kept);
        }
    }

    // A place read through a local reference: with `r` borrowing `list`, `r.head` is `list.head`. What a call
    // lent has no path when it isn't `list` itself, but something `within` it.
    const Place = struct { path: ?[]const u8, within: []const u8 };

    fn behind(c: *Checker, x: []const u8) Allocator.Error!?[]const Place {
        const k = c.name_around(x) orelse return null;
        const rest = if (std.mem.startsWith(u8, x[k.len..], ".*")) x[k.len + 2 ..] else x[k.len..];
        const to = try pointee(c.arena, try c.effects_of(k) orelse &.{});
        const targets = c.local_refs.get(k).?.targets;
        const out = try c.arena.alloc(Place, targets.len);
        for (out, targets) |*place, t| place.* = .{
            .path = if (to != null and try c.is_a(t, to.?[0].name)) try c.print("{s}{s}", .{ t, rest }) else null,
            .within = t,
        };
        return out;
    }

    fn is_a(c: *Checker, x: []const u8, name: []const u8) Allocator.Error!bool {
        const effects = try c.effects_of(x) orelse return false;
        for (try pointee(c.arena, effects) orelse effects) |e| {
            if (same_items(
                std.mem.trimStart(u8, if (std.mem.eql(u8, e.name, "own") and e.args.len == 1) e.args[0] else e.name, "*"),
                name,
            )) return true;
        }
        return false;
    }

    // What an argument lets the call keep: what it points at, and what's held there
    const Given = struct { itself: []const []const u8, held: []const []const u8, type: []const Effect };

    fn may_be_kept(c: *Checker, a: Arg, p: Param) Allocator.Error!Given {
        const x = a.name();
        return .{
            .itself = if (c.kind_of_ref(x) == .ref) try c.held_by(x) else if (param_kind(p) == .value) &.{} else try c.arena.dupe(
                []const u8,
                &.{x},
            ),
            .held = try c.all_held(x, 0),
            .type = p.effects,
        };
    }

    // What `a`, given for `p`, adds to a future's `field`: what the futures in it borrow there, or for one
    // that's started with it, all it lends. What's lent with `&` isn't changed.
    fn lent_for(c: *Checker, field: []const u8, a: Arg, p: Param, only_held: bool) Allocator.Error![]const []const u8 {
        for (try c.ref_fields(try pointee(c.arena, p.effects) orelse p.effects, a.name())) |r| {
            if (future_field(r.path) != null) return c.held_in(a.name(), field, 0);
        }
        const x = try c.may_be_kept(a, p);
        const itself = if (only_held) &.{} else x.itself;
        if (!std.mem.startsWith(u8, field, changed_field)) return joined(c.arena, itself, x.held);
        return c.changed_of(p, itself, x.held);
    }

    fn changed_of(c: *Checker, p: Param, itself: []const []const u8, held: []const []const u8) Allocator.Error![]const []const u8 {
        var out: []const []const u8 = if (param_kind(p) == .ref_mut) itself else &.{};
        for (held) |h| {
            if (c.kind_of_ref(h) == .ref_mut) out = try joined(c.arena, out, &.{h});
        }
        return out;
    }

    // Whether the reference at `slot` could point at what's given as `of`, or into it: a `&Node` can't point
    // into a list of `&Node`s, only at what they do
    fn may_point_into(c: *Checker, slot: []const u8, of: []const Effect) Allocator.Error!bool {
        const at = try pointee(c.arena, try c.effects_of(slot) orelse return true) orelse return true;
        const from = try pointee(c.arena, of) orelse of;
        return c.has_inside(from, at[0], &.{});
    }

    fn has_inside(c: *Checker, effects: []const Effect, want: Effect, inside: []const []const u8) Allocator.Error!bool {
        for (effects) |e| {
            if (std.mem.eql(u8, e.name, "ref") or std.mem.eql(u8, e.name, "refmut") or std.mem.eql(u8, e.name, "static")) continue;
            const name = std.mem.trimStart(
                u8,
                if (std.mem.eql(u8, e.name, "own") and e.args.len == 1) e.args[0] else e.name,
                "*",
            );
            if (same_items(name, std.mem.trimStart(u8, want.name, "*"))) return true;
            if (contains(inside, name)) continue;
            const deeper = try std.mem.concat(c.arena, []const u8, &.{ inside, &.{name} });
            if (try c.element_effects(
                &.{.{ .name = name }},
            )) |items| if (try c.has_inside(
                items,
                want,
                deeper,
            )) return true;
            for (c.structs) |st| {
                if (!std.mem.eql(u8, st.name, name)) continue;
                for (st.fields) |f| if (try c.has_inside(f.effects, want, deeper)) return true;
            }
        }
        return false;
    }

    // The references in `x`, by its type
    fn refs_in(c: *Checker, x: []const u8) Allocator.Error![]const RefField {
        return c.ref_fields(try c.effects_of(x) orelse return &.{}, x);
    }

    // The references in what `x` points at
    fn refs_behind(c: *Checker, x: []const u8) Allocator.Error![]const RefField {
        const effects = try c.effects_of(x) orelse return &.{};
        return c.ref_fields(try pointee(c.arena, effects) orelse effects, x);
    }

    // Everything the references in `x`, or in what it points at, borrow
    fn all_held(c: *Checker, x: []const u8, depth: usize) Allocator.Error![]const []const u8 {
        return c.held_in(x, "", depth);
    }

    // The same, for the references whose names end with `field`
    fn held_in(c: *Checker, x: []const u8, field: []const u8, depth: usize) Allocator.Error![]const []const u8 {
        var out: []const []const u8 = &.{};
        if (depth > c.local_refs.count() + 1) return out;
        for (c.local_refs.keys()) |k| {
            if (!std.mem.eql(u8, k, x) and is_under(k, x) and std.mem.endsWith(u8, k, field)) out = try joined(
                c.arena,
                out,
                try c.held_by(k),
            );
        }
        if (try c.behind(x)) |places| {
            for (places) |p| out = try joined(c.arena, out, try c.held_in(p.path orelse p.within, field, depth + 1));
        } else if (is_param(c.self, root(x))) for (try c.refs_behind(x)) |r| {
            if (!c.local_refs.contains(r.path) and std.mem.endsWith(u8, r.path, field)) out = try joined(c.arena, out, &.{r.path});
        };
        return out;
    }

    // What the `&` at `x` borrows. A copy of it borrows the same, not the place it was copied from; what a
    // parameter holds is named by where it is.
    fn held_by(c: *Checker, x: []const u8) Allocator.Error![]const []const u8 {
        return c.held_within(x, c.local_refs.count() + 1);
    }

    fn held_within(c: *Checker, x: []const u8, depth: usize) Allocator.Error![]const []const u8 {
        const itself = try c.arena.dupe([]const u8, &.{x});
        if (c.local_refs.get(x)) |r| return if (r.kind == .ref) r.targets else itself;
        if (is_param(c.self, root(x)) or depth == 0 or try c.effects_of(x) == null) return itself;
        var out: []const []const u8 = &.{};
        for (try c.behind(x) orelse return out) |p| {
            const held = if (p.path) |path| try c.held_within(path, depth - 1) else try c.all_held(p.within, 0);
            const known = p.path != null or held.len > 0 or try c.effects_of(p.within) != null;
            out = try joined(c.arena, out, if (known) held else itself);
        }
        return out;
    }

    // The nearest local reference `x` is read through
    fn name_around(c: *Checker, x: []const u8) ?[]const u8 {
        var nearest: ?[]const u8 = null;
        for (c.local_refs.keys()) |k| {
            if (is_under(x, k) and (nearest == null or k.len > nearest.?.len)) nearest = k;
        }
        return nearest;
    }

    fn ref_around(c: *Checker, x: []const u8) ?LocalRef {
        return c.local_refs.get(c.name_around(x) orelse return null);
    }

    fn kind_of_ref(c: *Checker, x: []const u8) ?Arg.Kind {
        return c.kind_at(x) orelse c.kind_held(x);
    }

    // `self.at`, a reference held by a parameter or by what a local reference reaches, known by its type
    fn kind_held(c: *Checker, x: []const u8) ?Arg.Kind {
        if (is_param(c.self, x) or !c.known_by_type(x)) return null;
        const effects = (c.effects_of(x) catch return null) orelse return null;
        if (has_effect(effects, "refmut")) return .ref_mut;
        return if (has_effect(effects, "ref")) .ref else null;
    }

    fn known_by_type(c: *Checker, x: []const u8) bool {
        if (is_param(c.self, root(x))) return true;
        const k = c.name_around(x) orelse return false;
        return k.len < x.len;
    }

    // Whether `x` is reached through a reference its root holds, so it lasts however the root changes
    fn lies_in_held(c: *Checker, x: []const u8) bool {
        if (future_field(x) != null) return true;
        for (c.refs_along(x)[1..]) |p| {
            const effects = (c.effects_of(p) catch return false) orelse return false;
            if (has_effect(effects, "ref") or has_effect(effects, "static")) return true;
        }
        return false;
    }

    // Whether everything `targets` are comes from the parameter `from`, or only from what it holds
    fn traced(c: *Checker, targets: []const []const u8, from: []const u8, only_held: bool) Allocator.Error!bool {
        // `at` moves along to `at.next`, so what it borrows may come round again
        var seen: std.ArrayList([]const u8) = .empty;
        try seen.appendSlice(c.arena, targets);
        var i: usize = 0;
        while (i < seen.items.len) : (i += 1) {
            const t = seen.items[i];
            if (is_string(t) or c.is_static(t)) continue;
            if (std.mem.eql(u8, root(t), from)) {
                // A parameter's own memory lasts only if it was lent
                const was_lent = for (c.self.params) |p| {
                    if (std.mem.eql(u8, p.name, from)) break param_kind(p) != .value;
                } else false;
                if ((was_lent and !only_held) or c.lies_in_held(t) or c.kind_held(t) != null) continue;
                return false;
            }
            const r = c.ref_around(t) orelse return false;
            for (r.targets) |of| if (!contains(seen.items, of)) try seen.append(c.arena, of);
        }
        return true;
    }

    // Giving away `files[i]` would leave the checker unable to tell which items are left
    fn one_item(c: *Checker, x: []const u8) Allocator.Error!bool {
        const at = std.mem.indexOf(u8, x, "[]") orelse return false;
        try c.report(
            try c.print("can't give away one item of `{s}`, since which items are left couldn't be known", .{x[0..at]}),
            try c.print("take them all with `for ({s}) |item|`", .{x[0..at]}),
        );
        return true;
    }

    fn check_write_then(c: *Checker, before: Env, x: []const u8) Allocator.Error!Paths {
        var env = before;
        try c.check_write(&env, x);
        return c.one(env);
    }

    fn check_write(c: *Checker, env: *Env, x: []const u8) Allocator.Error!void {
        const op = try c.print("write `{s}`", .{root(x)});
        try c.check_loans(x, true, op);
        try c.check_sharers(env.*, x, op);
        if (c.ref_kind(x) == .ref) {
            const r = c.shared_ref(x).?;
            if (c.lasts(r)) return c.report(try c.print("`{s}` points at static data, which never changes", .{r}), null);
            if (std.mem.endsWith(u8, r, "[]")) return c.report(
                try c.print("the items of `{s}` are `&` references, so they can't be written through", .{r[0 .. r.len - 2]}),
                try c.print("make them `&mut`, and every reference on the way to them", .{}),
            );
            try c.report(
                try c.print("`{s}` is a `&` reference, so it can't be written through", .{r}),
                try c.make_mut_help(r),
            );
        } else if (c.ref_kind(x) == null) {
            // Writing an item that isn't written yet is how it gets written
            try c.require_state(env.*, x, "writing it", true);
            try c.change(env, x);
        }
    }

    // Passes are repeated, quietly, until the paths at the top stop changing. States only grow, and there
    // are finitely many of them and of ways to share, so this ends. Then one more pass reports what's wrong.
    fn check_loop(c: *Checker, entry: Env, l: Stmt.Loop) Allocator.Error!Paths {
        const was_muted = c.muted;
        c.muted = true;
        const refs = try c.local_refs.clone(c.arena);
        var top = try c.one(entry);
        while (true) {
            const next = try c.merge(top, (try c.loop_pass(top, l, entry)).next);
            // No pass may have run yet, or the one before may have left what it borrowed
            try c.join_refs(refs);
            if (same_paths(next, top)) break;
            top = next;
        }
        c.muted = was_muted;
        const pass = try c.loop_pass(top, l, entry);
        try c.join_refs(refs);
        try c.join_refs(pass.break_refs);
        // The loop ends when the condition is false, or at a `break`
        const exits = try c.merge(pass.tested, pass.broken);
        var out: std.ArrayList(Env) = .empty;
        for (exits) |e| {
            var exit = e;
            // Every item was taken by some pass
            for (l.takes) |source| try c.consume(&exit, try c.print("{s}[]", .{source}), .moved);
            try out.append(c.arena, exit);
        }
        return out.items;
    }

    const Pass = struct { tested: Paths, next: Paths, broken: Paths, break_refs: LocalRefs };

    // `continue` goes on to the next pass like the end of the body does
    fn loop_pass(c: *Checker, top: Paths, l: Stmt.Loop, entry: Env) Allocator.Error!Pass {
        try c.loops.append(c.arena, .{ .takes = l.takes });
        const tested = try c.check_block(top, l.condition);
        const end = try c.check_block(tested, l.body);
        const exits = c.loops.pop().?;
        try c.join_refs(exits.continue_refs);
        return .{
            .tested = tested,
            .next = try c.leave_body(try c.merge(end, exits.continues), entry),
            .broken = try c.leave_body(exits.breaks, entry),
            .break_refs = exits.break_refs,
        };
    }

    // What the body declared is gone once a pass ends, so if it may still be Live it leaks
    fn leave_body(c: *Checker, paths: Paths, entry: Env) Allocator.Error!Paths {
        var out: Paths = &.{};
        for (paths) |left| out = try c.merge(out, try c.one(try c.leave_pass(left, entry)));
        return out;
    }

    fn leave_pass(c: *Checker, left: Env, entry: Env) Allocator.Error!Env {
        var kept: Env = .empty;
        var reported: std.ArrayList([]const u8) = .empty;
        var it = left.iterator();
        while (it.next()) |e| {
            const x = e.key_ptr.*;
            if (entry.contains(x)) {
                try kept.put(c.arena, x, e.value_ptr.*);
            } else if (contains(reported.items, x) or try c.other_holder(left, x, entry)) {
                continue;
            } else if (e.value_ptr.set.contains(.live)) {
                try reported.appendSlice(c.arena, try c.group(left, x));
                try c.report_at(
                    c.self.declared(root(x)) orelse c.place,
                    try c.print("`{s}` is created in the loop but may still be Live at the end of a pass, so it leaks", .{x}),
                    try c.print("free `{s}` before the end of the loop body", .{x}),
                );
            }
        }
        // Links to what the body declared go with it
        for (left.shares) |link| {
            if (kept.contains(link.name) and kept.contains(link.source)) try kept.share(c.arena, link);
        }
        return kept;
    }

    // A failed call is rolled back, so `catch` starts from the state before it. A future is used up by
    // waiting for it, whether its call failed or not.
    fn check_call(c: *Checker, written_before: Env, call: Call, declares: ?[]const u8) Allocator.Error!Paths {
        if (declares) |x| c.forget_refs(written_before, x);
        var env = try written_before.clone(c.arena);
        const callee = try c.apply_call(&env, call);
        var before = written_before;
        if (callee) |f| if (f.builtin) |b| if ((b == .await_call or b == .cancel) and call.args.len == 1) {
            before = try written_before.clone(c.arena);
            try c.consume(&before, call.args[0].name(), .freed);
        };
        const owned = try c.gives(callee);
        if (declares) |x| if (callee) |f| if (try c.effects_of(x) == null) try c.name_type(x, f.returns);
        if (declares == null and owned) {
            try c.report(
                try c.print("`{s}` returns an owned value, but it's dropped here, so it leaks", .{call.func}),
                "keep it, e.g. `x: Bar = ...;`, and free it when you're done",
            );
        }
        if (declares) |x| {
            // What's given to a place reached through a reference becomes that place's, like an item in `f.* = try open();`
            const through_ref = if (c.ref_name(x)) |r| !std.mem.eql(u8, r, x) else false;
            if (callee) |f| if (!through_ref) {
                const made = if (f.builtin) |b| b == .create else false;
                var starts_null: ?[]const u8 = null;
                for (try c.leaves(f.returns, x)) |k| {
                    // What `create` makes starts with its fields' defaults, and null is the only one that
                    // something owned that may be null can have
                    if (made and !std.mem.eql(u8, k, x) and has_effect(try c.effects_of(k) orelse &.{}, "nullable")) starts_null = k;
                    const nothing = if (starts_null) |n| is_under(k, n) else false;
                    try env.put(c.arena, k, .just(if (nothing) .null else .live));
                }
                try c.not_held(&env, f.returns, x);
            };
            if (callee) |f| if (f.builtin) |b| if (b == .alloc and !std.mem.eql(u8, call.args[1].name(), "0")) {
                try env.put(c.arena, try c.print("{s}[]", .{x}), .just(.undefined));
            };
            if (callee) |f| if (f.builtin) |b| switch (b) {
                .start, .concurrent => if (f.params.len == call.args.len) try c.lend_started(env, x, f, call),
                .await_call, .cancel => |name| try c.lend_awaited(env, x, name, call.args[0].name()),
                else => {},
            };
            if (callee) |f| if (f.params.len == call.args.len) {
                const from = try lenders(c.arena, f);
                var targets: []const []const u8 = &.{};
                for (from) |l| {
                    const a = call.args[l.param].name();
                    // A value given for `from<gpa>` lends what it holds
                    const held = if (l.held or param_kind(f.params[l.param]) == .value) try c.all_held(a, 0) else &.{};
                    targets = try joined(c.arena, targets, if (l.held or held.len > 0) held else &.{a});
                }
                if (from.len > 0) for (try c.ref_fields(f.returns, x)) |r| {
                    if (future_field(r.path)) |field| {
                        var lent: []const []const u8 = &.{};
                        for (from) |l| lent = try joined(c.arena, lent, try c.lent_for(
                            field,
                            call.args[l.param],
                            f.params[l.param],
                            l.held,
                        ));
                        if (lent.len > 0) try c.bind_all(env, r.path, r.kind, lent);
                        continue;
                    }
                    try c.bind_all(env, r.path, r.kind, targets);
                    // Only an arena's allocator makes a `&mut`, and what it points to is new
                    if (f.builtin != null and r.kind == .ref_mut) c.local_refs.getPtr(r.path).?.fresh = true;
                };
            };
        }
        env.rebinding = null;
        if (callee) |f| if (f.builtin) |b| if ((b == .await_call or b == .cancel) and call.args.len == 1) {
            for (try c.group(written_before, call.args[0].name())) |k| c.end_loans(k);
        };
        if (callee) |f| if (f.params.len == call.args.len) for (f.params, call.args) |p, a| {
            const into = find_effect(p.effects, "into") orelse continue;
            for (f.params, call.args) |q, holder| {
                if (contains(into.args, q.name)) try c.keep_in(holder.name(), a, p, 0);
            }
        };
        switch (call.on_error) {
            // On error this function exits and is rolled back too
            .cannot_fail, .propagate => return c.one(env),
            .handle => |handler| {
                const refs = try c.local_refs.clone(c.arena);
                const after_handler = try c.check_block(try c.one(before), handler);
                try c.join_refs(refs);
                if (declares) |x| if (after_handler.len > 0) {
                    try c.report(
                        try c.print("the `catch` block for `{s}` must leave the function", .{x}),
                        "a block gives no value; end it with `return`, or use `catch <value>`",
                    );
                    return c.one(env);
                };
                return c.merge(try c.one(env), after_handler);
            },
            .replace => |replacement| {
                const r = replacement orelse {
                    if (declares) |x| try c.check_same_ownership(x, call, owned, false);
                    return c.merge(try c.one(env), try c.one(before));
                };
                if (declares) |x| try c.check_same_ownership(x, call, owned, try c.gives(c.find_fn(r.func)));
                const given = try c.local_refs.clone(c.arena);
                const replaced = try c.check_call(before, r.*, declares);
                try c.join_refs(given);
                return c.merge(try c.one(env), replaced);
            },
            // Each arm starts from the state before the call, like a `catch` block
            .cases => |cases| {
                var out = try c.one(env);
                for (cases) |case| {
                    const given = try c.local_refs.clone(c.arena);
                    const after = try c.check_block(try c.one(before), case.body);
                    try c.join_refs(given);
                    if (declares) |x| if (after.len > 0) {
                        if (!case.gives) {
                            try c.report(
                                try c.print("the `catch` arm for `{s}` must leave the function, or give it a value", .{x}),
                                "a block gives no value; end it with `return`, or make the arm a value",
                            );
                        }
                        for (after) |e| try c.check_same_ownership(
                            x,
                            call,
                            owned,
                            (try c.keys(e, x, false)).len > 0,
                        );
                    };
                    out = try c.merge(out, after);
                }
                return out;
            },
        }
    }

    // `f = io.async(g, ...)`: what `g` is lent, or what it's given holds, is borrowed until `f` is awaited
    fn lend_started(c: *Checker, env: Env, f: []const u8, start: *const FnDecl, call: Call) Allocator.Error!void {
        for (start.params, call.args) |p, a| {
            const given = try c.may_be_kept(a, p);
            const changed = try c.changed_of(p, given.itself, given.held);
            for ([_][]const u8{
                lent_field,
                held_field,
                changed_field,
            }, [_][]const []const u8{
                given.itself,
                given.held,
                changed,
            }) |field, targets| {
                if (targets.len > 0) try c.bind_all(env, try c.print("{s}{s}{s}", .{ f, field, p.name }), .ref, targets);
            }
        }
    }

    // `x = f.await()`: `x` borrows what `g` says it does, from what `g` was given
    fn lend_awaited(c: *Checker, env: Env, x: []const u8, name: []const u8, f: []const u8) Allocator.Error!void {
        const started = c.find_fn(name) orelse return;
        var targets: []const []const u8 = &.{};
        for (try lenders(c.arena, started)) |l| {
            const p = started.params[l.param];
            const held = l.held or param_kind(p) == .value;
            const lent = try c.print("{s}{s}{s}", .{ f, if (held) held_field else lent_field, p.name });
            targets = try joined(
                c.arena,
                targets,
                if (c.local_refs.get(lent)) |r| r.targets else if (is_param(c.self, root(f))) &.{lent} else &.{},
            );
        }
        if (targets.len > 0) for (try c.ref_fields(started.returns, x)) |r| try c.bind_all(env, r.path, r.kind, targets);
    }

    // Once the future `f` is awaited, or is null, its call has ended
    fn end_loans(c: *Checker, f: []const u8) void {
        var i: usize = 0;
        while (i < c.local_refs.count()) {
            const k = c.local_refs.keys()[i];
            const rest = if (is_under(k, f)) k[f.len..] else "";
            for ([_][]const u8{ lent_field, held_field, changed_field }) |field| {
                if (std.mem.startsWith(u8, rest, field)) break;
            } else {
                i += 1;
                continue;
            }
            c.local_refs.swapRemoveAt(i);
        }
    }

    fn check_same_ownership(c: *Checker, x: []const u8, call: Call, on_success: bool, on_failure: bool) Allocator.Error!void {
        if (on_success == on_failure) return;
        try c.report(
            try c.print("`{s}` is owned only when `{s}` {s}", .{ x, call.func, if (on_success) "succeeds" else "fails" }),
            "both sides of `catch` must give an owned value, or neither",
        );
    }

    fn apply_call(c: *Checker, env: *Env, call: Call) Allocator.Error!?*const FnDecl {
        const callee = c.find_fn(call.func) orelse {
            try c.report(try c.print("call to unknown function `{s}`", .{call.func}), null);
            return null;
        };
        try c.check_error_handling(callee, call.on_error);
        if (callee.params.len != call.args.len) {
            try c.report(try c.print("`{s}` takes {d} arguments but got {d}", .{
                callee.name, callee.params.len, call.args.len,
            }), null);
            return callee;
        }
        try c.check_aliasing(env.*, callee, call.args);
        for (callee.params, call.args) |p, a| {
            const x = a.name();
            const held = c.ref_kind(x);
            const owned = (try c.leaves(p.effects, x)).len > 0;
            if (held != null and owned and !(held == .ref_mut and has_effect(p.effects, "keeps"))) {
                try c.report(
                    try c.print("`{s}` is only borrowed, so it can't be given to `{s}`", .{ x, callee.name }),
                    try c.print("`{s}` takes ownership of it, and only the owner of a value can give it away", .{callee.name}),
                );
                continue;
            }
            if (held == .ref and a == .ref_mut) {
                try c.report(
                    try c.print("can't take `&mut {s}` from a `&` reference", .{x}),
                    try c.make_mut_help(x),
                );
                continue;
            }
            if (a == .ref and is_string(x) and param_kind(p) == .ref_mut) {
                try c.report(
                    try c.print("`{s}` is a string literal, which can't be written, but `{s}` may change it", .{ x, callee.name }),
                    "give it an array of your own, e.g. `bytes: [3]u8 = .{ 'a', 'b', 'c' };`",
                );
                continue;
            }
            // It's there for the whole run, so C may keep it
            if (a == .ref and is_string(x) and is_c_pointer(p)) continue;
            if (c.passed_kind(a) != param_kind(p)) {
                const expected = Arg.of(param_kind(p), x);
                try c.report(
                    try c.print("`{s}` expects `{f}`, but got {s}", .{ callee.name, expected, try c.describe(a) }),
                    try c.print("`{s}` {s}; pass `{f}`", .{ callee.name, why_passed(p, owned), expected }),
                );
                continue;
            }
            switch (a) {
                .value => if (owned) {
                    // `realloc` keeps its items, so only freeing them asks whether they're consumed
                    if (callee.builtin != null and std.mem.eql(u8, ownership(p) orelse "", "frees")) {
                        try c.check_destroy(env.*, x);
                    } else try c.require_live(env.*, x, try c.print("passing it to `{s}`", .{callee.name}));
                    const effect = ownership(p) orelse "";
                    if (!std.mem.eql(u8, effect, "keeps") and try c.one_item(x)) continue;
                    if (std.mem.eql(u8, effect, "frees")) {
                        try c.consume(env, x, .freed);
                    } else if (std.mem.eql(u8, effect, "moves")) {
                        try c.consume(env, x, .moved);
                    } else try c.change(env, x);
                } else if (held == null and !computed(x)) {
                    try c.require_live(env.*, x, try c.print("passing it to `{s}`", .{callee.name}));
                },
                // Untracked values, like an i64, have nothing to check
                .ref, .ref_mut => if (held == null) {
                    try c.require_live(env.*, x, try c.print("borrowing it for `{s}`", .{callee.name}));
                    if (a == .ref_mut) {
                        try c.change(env, x);
                        try c.lent_variant(env, p.effects, x);
                    }
                },
            }
            const exclusive = try c.exclusive_use(env.*, a);
            const op = try c.print("pass `{f}` to `{s}`", .{ a, callee.name });
            try c.check_loans(x, exclusive, op);
            if (exclusive) try c.check_sharers(env.*, x, op);
        }
        return callee;
    }

    // Two copies of an i64, or two `&` borrows, are fine
    fn check_aliasing(c: *Checker, env: Env, callee: *const FnDecl, args: []const Arg) Allocator.Error!void {
        for (args, 0..) |a, i| {
            for (args[i + 1 ..]) |b| {
                if (!try c.same_value(a.name(), b.name()) or computed(a.name()) or computed(b.name())) continue;
                if (!try c.exclusive_use(env, a) and !try c.exclusive_use(env, b)) continue;
                try c.report(
                    try c.print("`{s}` is passed to `{s}` twice, as `{f}` and `{f}`", .{ a.name(), callee.name, a, b }),
                    try c.print("a `&mut` borrow or an owned value given whole must be the only use of `{s}` in a call", .{a.name()}),
                );
            }
        }
    }

    // `list` and what `list.at(1)` gave, which points into it
    fn same_value(c: *Checker, a: []const u8, b: []const u8) Allocator.Error!bool {
        if (overlaps(a, b)) return true;
        for ([_][2][]const u8{ .{ a, b }, .{ b, a } }) |pair| {
            if (c.local_refs.contains(pair[0]) and try c.borrows_from(pair[0], root(pair[1]))) return true;
        }
        return false;
    }

    fn exclusive_use(c: *Checker, env: Env, a: Arg) Allocator.Error!bool {
        return switch (c.passed_kind(a)) {
            .ref_mut => true,
            .ref => false,
            .value => (try c.keys(env, a.name(), false)).len > 0 or try c.holds_mut(a.name()),
        };
    }

    fn holds_mut(c: *Checker, x: []const u8) Allocator.Error!bool {
        for (try c.refs_under(x)) |k| {
            if (c.ref_kind(k) == .ref_mut) return true;
        }
        return false;
    }

    fn check_borrow(c: *Checker, env: *Env, b: Stmt.Borrow) Allocator.Error!void {
        c.forget_refs(env.*, b.ref);
        defer env.rebinding = null;
        const kind: Arg.Kind = if (b.exclusive) .ref_mut else .ref;
        if (c.ref_kind(b.target)) |held| {
            if (held == .ref and kind == .ref_mut) {
                try c.report(
                    try c.print("can't take `&mut {s}` from a `&` reference", .{b.target}),
                    try c.make_mut_help(b.target),
                );
            }
        } else {
            try c.require_live(env.*, b.target, try c.print("borrowing it as `{s}`", .{b.ref}));
            if (b.exclusive) try c.change(env, b.target);
        }
        try c.check_loans(b.target, b.exclusive, try c.print("take `{f}`", .{Arg.of(kind, b.target)}));
        try c.bind(env.*, b.ref, kind, b.target);
    }

    fn check_loans(c: *Checker, path: []const u8, exclusive: bool, op: []const u8) Allocator.Error!void {
        if (!exclusive) return c.check_changing(path, op);
        const x = root(path);
        var it = c.local_refs.iterator();
        while (it.next()) |entry| {
            const r = entry.key_ptr.*;
            if (!try c.borrows_from(r, x) or !c.used_from_here(r)) continue;
            try c.report(
                try c.print(
                    "can't {s} while `{s}` borrows it{s}",
                    .{ op, short_name(r), if (entry.value_ptr.kind == .ref_mut) " with `&mut`" else "" },
                ),
                try c.print("`{s}` is used later; this is allowed after its last use", .{short_name(r)}),
            );
        }
        try c.check_through(path, op);
    }

    // Reading is only kept from what a call running alongside can change
    fn check_changing(c: *Checker, path: []const u8, op: []const u8) Allocator.Error!void {
        for (c.local_refs.keys()) |r| {
            if (std.mem.find(u8, r, changed_field) == null) continue;
            if (!try c.borrows_from(r, root(path)) or !c.used_from_here(r)) continue;
            return c.report(
                try c.print("can't {s} while `{s}` can change it", .{ op, short_name(r) }),
                try c.print("await `{s}` first", .{short_name(r)}),
            );
        }
    }

    // `u: ~File = t;` makes `u` and `t` the same file, so what borrows `t` borrows `u`
    fn check_sharers(c: *Checker, env: Env, x: []const u8, op: []const u8) Allocator.Error!void {
        var checked: []const []const u8 = &.{root(x)};
        const around: []const []const u8 = if (owned_around(env, x)) |k| &.{k} else &.{};
        for (try joined(c.arena, try c.keys(env, x, false), around)) |k| for (try c.group(env, k)) |m| {
            if (contains(checked, root(m))) continue;
            checked = try joined(c.arena, checked, &.{root(m)});
            try c.check_loans(m, true, op);
        };
    }

    // Changing `c` can change what its `&mut` fields point to, and changing through `r = &mut c` changes `c`.
    // Each of those targets must have no other reference used later, apart from the ones this goes through.
    fn check_through(c: *Checker, path: []const u8, op: []const u8) Allocator.Error!void {
        var nodes: std.ArrayList([]const u8) = .empty;
        var via: std.ArrayList([]const u8) = .empty;
        try nodes.append(c.arena, path);
        var i: usize = 0;
        while (i < nodes.items.len) : (i += 1) {
            var it = c.local_refs.iterator();
            while (it.next()) |e| {
                const k = e.key_ptr.*;
                if (e.value_ptr.kind != .ref_mut or e.value_ptr.fresh or !overlaps(k, nodes.items[i]) or contains(via.items, k)) continue;
                for (e.value_ptr.targets) |target| {
                    try via.append(c.arena, k);
                    try nodes.append(c.arena, target);
                }
            }
        }
        const x = root(path);
        for (nodes.items[1..], via.items) |target, through| {
            var it = c.local_refs.iterator();
            while (it.next()) |e| {
                const r = e.key_ptr.*;
                // Reborrows of `path` were checked against it already, and the chain itself is what's in use
                if (contains(via.items, r) or is_under(r, x) or try c.borrows_from(r, x)) continue;
                if (!try c.borrows_from(r, target) or !c.used_from_here(r)) continue;
                try c.report(
                    try c.print("can't {s} while `{s}` borrows `{s}`", .{ op, short_name(r), root(target) }),
                    try c.print("`{s}` is used later, and this can change `{s}` through `{s}`", .{ short_name(r), root(target), through }),
                );
            }
        }
    }

    fn borrows_from(c: *Checker, r: []const u8, x: []const u8) Allocator.Error!bool {
        return c.reaches(c.local_refs.get(r).?.targets, x);
    }

    fn reaches(c: *Checker, targets: []const []const u8, x: []const u8) Allocator.Error!bool {
        var seen: std.ArrayList([]const u8) = .empty;
        try seen.appendSlice(c.arena, targets);
        var i: usize = 0;
        while (i < seen.items.len) : (i += 1) {
            const target = seen.items[i];
            // What a parameter holds is its caller's, and stays when where it's held changes
            if (is_param(c.self, root(target)) and c.lies_in_held(target)) continue;
            if (is_under(target, x)) return true;
            var it = c.local_refs.iterator();
            while (it.next()) |e| {
                if (!overlaps(e.key_ptr.*, target)) continue;
                for (e.value_ptr.targets) |of| if (!contains(seen.items, of)) try seen.append(c.arena, of);
            }
        }
        return false;
    }

    // In outer blocks the first statement is the one containing this point, so it only counts in the innermost
    fn used_from_here(c: *Checker, r: []const u8) bool {
        const blocks = c.remaining.items;
        var depth = blocks.len;
        while (depth > 0) {
            depth -= 1;
            const stmts = blocks[depth];
            const innermost = depth + 1 == blocks.len;
            // A loop around this point runs again, so everything in it is later too,
            // unless `r` is declared afresh in each pass
            if (!innermost and stmts[0] == .loop) {
                const l = stmts[0].loop;
                if (!block_declares(l.condition, r) and !block_declares(l.body, r) and mentions(stmts[0], r)) return true;
            }
            const from: usize = if (innermost) 0 else 1;
            for (stmts[from..]) |s| {
                if (mentions(s, r)) return true;
                // Nothing after it runs
                switch (s) {
                    .ret, .ret_value, .ret_computed, .ret_error, .ret_caught => return false,
                    else => {},
                }
            }
        }
        return false;
    }

    fn group(c: *Checker, env: Env, x: []const u8) Allocator.Error![]const []const u8 {
        var members: std.ArrayList([]const u8) = .empty;
        try members.append(c.arena, x);
        var i: usize = 0;
        while (i < members.items.len) : (i += 1) {
            const m = members.items[i];
            for (env.shares) |link| {
                const other = if (std.mem.eql(u8, link.name, m))
                    link.source
                else if (std.mem.eql(u8, link.source, m))
                    link.name
                else
                    continue;
                // `ps[]` is both `p` and `q` after `ps = .{ p, q };`, but `p` isn't `q`
                if (has_items(m) and !has_items(x) and !has_items(other)) continue;
                if (!contains(members.items, other)) try members.append(c.arena, other);
            }
        }
        return members.items;
    }

    fn other_holder(c: *Checker, env: Env, x: []const u8, scope: ?Env) Allocator.Error!bool {
        for ((try c.group(env, x))[1..]) |other| {
            if (scope) |s| if (!s.contains(other)) continue;
            if (env.get(other)) |s| if (s.set.contains(.live)) return true;
        }
        return false;
    }

    fn group_state(c: *Checker, env: Env, x: []const u8) Allocator.Error!StateSet {
        var out: StateSet = .{ .set = .empty };
        for (try c.group(env, x)) |m| {
            if (env.get(m)) |s| out = out.merge(s);
        }
        out.set.remove(.changed);
        return if (out.set.count() == 0) env.get(x).? else out;
    }

    fn change(c: *Checker, env: *Env, x: []const u8) Allocator.Error!void {
        for (try c.keys(env.*, x, true)) |k| {
            for ((try c.group(env.*, k))[1..]) |m| {
                if (env.contains(m)) try env.put(c.arena, m, .just(.changed));
            }
        }
    }

    fn consume(c: *Checker, env: *Env, x: []const u8, state: states.State) Allocator.Error!void {
        for (try c.keys(env.*, x, false)) |k| {
            for (try c.group(env.*, k)) |m| {
                if (env.contains(m)) try env.put(c.arena, m, .just(state));
            }
        }
    }

    fn keys(c: *Checker, env: Env, x: []const u8, around: bool) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (env.keys()) |k| {
            if (is_under(k, x) or (around and is_under(x, k))) try out.append(c.arena, k);
        }
        return out.items;
    }

    // What must be consumed in a value with these effects, named under `x`: `x` itself for `own<T>`,
    // and for a struct, each owned field. References hold nothing to consume.
    fn leaves(c: *Checker, effects: []const Effect, x: []const u8) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        try c.collect_leaves(&out, effects, x, &.{});
        return out.items;
    }

    fn collect_leaves(c: *Checker, out: *std.ArrayList([]const u8), effects: []const Effect, x: []const u8, inside: []const []const u8) Allocator.Error!void {
        if (has_effect(effects, "ref") or has_effect(effects, "refmut")) return;
        // An owned slice is one block of memory, and items that need cleanup are tracked too, all as one
        if (find_effect(effects, "own")) |e| if (e.args.len == 1 and std.mem.startsWith(u8, e.args[0], "[]")) {
            try out.append(c.arena, x);
            if (try c.element_effects(effects)) |items| try c.collect_leaves(
                out,
                items,
                try c.print("{s}[]", .{x}),
                inside,
            );
            return;
        };
        if (try c.element_effects(effects)) |items| return c.collect_leaves(
            out,
            items,
            try c.print("{s}[]", .{x}),
            inside,
        );
        var names: std.ArrayList([]const u8) = .empty;
        for (effects) |e| {
            if (std.mem.eql(u8, e.name, "own")) {
                try out.append(c.arena, x);
                // `own` reaches the fields: what they own is part of what the owner must consume
                if (e.args.len == 1) try names.append(c.arena, std.mem.trimStart(u8, e.args[0], "*"));
            } else try names.append(c.arena, e.name);
        }
        for (names.items) |name| {
            if (contains(inside, name)) continue;
            for (c.structs) |st| {
                if (!std.mem.eql(u8, st.name, name)) continue;
                const deeper = try std.mem.concat(c.arena, []const u8, &.{ inside, &.{name} });
                for (st.fields) |field| try c.collect_leaves(
                    out,
                    field.effects,
                    try c.print("{s}.{s}", .{ x, field.name }),
                    deeper,
                );
            }
        }
    }

    // A tagged union lent with `&mut` comes back as the variant the parameter says, owning what that
    // variant holds, or as any variant, which may each own what they hold
    fn lent_variant(c: *Checker, env: *Env, effects: []const Effect, x: []const u8) Allocator.Error!void {
        const st = c.tagged_union(try c.effects_of(x) orelse return) orelse return;
        const to: ?[]const u8 = for (effects) |e| {
            if (e.args.len == 1 and std.mem.eql(u8, e.name, st.name)) {
                const arrow = std.mem.indexOf(u8, e.args[0], " -> ");
                break if (arrow) |a| e.args[0][a + " -> ".len ..] else e.args[0];
            }
        } else null;
        for (st.fields) |f| {
            var state: StateSet = .just(.live);
            if (to) |v| {
                if (!std.mem.eql(u8, f.name, v)) state = .just(.null);
            } else state.set.insert(.null);
            for (try c.leaves(
                f.effects,
                try c.print("{s}.{s}", .{ x, f.name }),
            )) |k| try env.put(
                c.arena,
                k,
                state,
            );
        }
    }

    fn tagged_union(c: *Checker, effects: []const Effect) ?StructDecl {
        for (effects) |e| for (c.structs) |st| {
            if (std.mem.eql(u8, st.name, e.name) and st.kind == .tagged_union) return st;
        };
        return null;
    }

    // `x: Named<none>`: what the other variants would own isn't there, as in a null optional. Which
    // variant it is, the variants system makes sure of.
    fn not_held(c: *Checker, env: *Env, effects: []const Effect, x: []const u8) Allocator.Error!void {
        for (effects) |e| {
            if (e.args.len != 1) continue;
            const st = for (c.structs) |st| {
                if (std.mem.eql(u8, st.name, e.name)) break st;
            } else continue;
            if (st.kind != .tagged_union) continue;
            const arrow = std.mem.indexOf(u8, e.args[0], " -> ");
            const held = if (arrow) |a| e.args[0][0..a] else e.args[0];
            if (std.mem.eql(u8, held, "_")) return;
            for (st.fields) |f| {
                if (std.mem.eql(u8, f.name, held)) continue;
                for (try c.leaves(f.effects, try c.print(
                    "{s}.{s}",
                    .{ x, f.name },
                ))) |k| try env.put(
                    c.arena,
                    k,
                    .just(.null),
                );
            }
            return;
        }
    }

    fn frees_itself(c: *Checker, p: Param) bool {
        const declared = ownership(p) orelse return false;
        if (!std.mem.eql(u8, declared, "frees")) return false;
        const t = for (p.effects) |e| {
            if (std.mem.eql(u8, e.name, "own") and e.args.len == 1) break e.args[0];
        } else return false;
        const owner = c.self.name;
        return owner.len > t.len and std.mem.startsWith(u8, owner, t) and owner[t.len] == '.';
    }

    fn effects_of(c: *Checker, x: []const u8) Allocator.Error!?[]const Effect {
        // `l.pop()` is named by its text, which has dots of its own
        const named = for (c.unwritten.keys()) |k| {
            if (is_under(x, k)) break k;
        } else null;
        var parts = std.mem.splitScalar(u8, if (named) |k| x[k.len..] else x, '.');
        const first = parts.first();
        const name = if (named != null) "" else root(first);
        var effects: []const Effect = if (named) |k| c.unwritten.get(k).? else for (c.self.params) |p| {
            if (std.mem.eql(u8, p.name, name)) break p.effects;
        } else for (c.self.locals) |l| {
            if (std.mem.eql(u8, l.name, name)) break l.effects;
        } else return null;
        effects = try c.items_effects(effects, first[name.len..]) orelse return null;
        while (parts.next()) |part| {
            const field = part[0 .. std.mem.indexOfScalar(u8, part, '[') orelse part.len];
            effects = c.field_effects(effects, field) orelse return null;
            effects = try c.items_effects(effects, part[field.len..]) orelse return null;
        }
        return effects;
    }

    fn items_effects(c: *Checker, effects: []const Effect, suffix: []const u8) Allocator.Error!?[]const Effect {
        var out = effects;
        var rest = suffix;
        while (std.mem.startsWith(u8, rest, "[]")) : (rest = rest[2..]) {
            out = try c.element_effects(out) orelse return null;
        }
        return out;
    }

    // `[2]~File` holds `own<File>`s; `&[]Point` lends `Point`s; `[2]&mut Bar` holds `&mut Bar`s
    fn element_effects(c: *Checker, effects: []const Effect) Allocator.Error!?[]const Effect {
        for (effects) |e| {
            const name = if (e.args.len == 1) e.args[0] else e.name;
            if (!std.mem.startsWith(u8, name, "[")) continue;
            const item = name[(std.mem.indexOfScalar(u8, name, ']') orelse continue) + 1 ..];
            const effect: Effect = if (std.mem.startsWith(u8, item, "~"))
                .{ .name = "own", .args = try c.arena.dupe([]const u8, &.{item[1..]}) }
            else if (std.mem.startsWith(u8, item, "&mut "))
                .{ .name = "refmut", .args = try c.arena.dupe([]const u8, &.{item[5..]}) }
            else if (std.mem.startsWith(u8, item, "&"))
                .{ .name = "ref", .args = try c.arena.dupe([]const u8, &.{item[1..]}) }
            else
                .{ .name = item };
            return try c.arena.dupe(Effect, &.{effect});
        }
        return null;
    }

    fn field_effects(c: *Checker, effects: []const Effect, field: []const u8) ?[]const Effect {
        for (effects) |e| {
            const name = if (e.args.len == 1) std.mem.trimStart(u8, e.args[0], "*") else e.name;
            for (c.structs) |st| {
                if (!std.mem.eql(u8, st.name, name)) continue;
                for (st.fields) |f| {
                    if (std.mem.eql(u8, f.name, field)) return f.effects;
                }
            }
        }
        return null;
    }

    // Whether calling `f` hands over something that must be consumed
    fn gives(c: *Checker, f: ?*const FnDecl) Allocator.Error!bool {
        const callee = f orelse return false;
        return (try c.leaves(callee.returns, "result")).len > 0;
    }

    fn returns_value(c: *Checker, f: *const FnDecl) Allocator.Error!bool {
        return try c.gives(f) or return_kind(f) != null;
    }

    fn make_mut_help(c: *Checker, x: []const u8) Allocator.Error![]const u8 {
        return c.print("make `{s}` a `&mut` {s}", .{ x, if (is_param(c.self, x)) "parameter" else "borrow" });
    }

    fn ref_kind(c: *Checker, path: []const u8) ?Arg.Kind {
        if (c.shared_ref(path) != null) return .ref;
        for (c.refs_along(path)) |r| {
            if (c.kind_at(r) != null) return .ref_mut;
        }
        return null;
    }

    // The first `&` reference a path goes through
    fn shared_ref(c: *Checker, path: []const u8) ?[]const u8 {
        for (c.refs_along(path)) |r| {
            if (c.kind_at(r) == .ref) return r;
        }
        return null;
    }

    // `items`, `items[]` and `items[].x` for `items[].x`: where a reference could be on the way
    fn refs_along(c: *Checker, path: []const u8) []const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var end = root(path).len;
        while (true) {
            out.append(c.arena, path[0..end]) catch return out.items;
            if (end == path.len) return out.items;
            end = std.mem.indexOfAnyPos(u8, path, end + 1, ".[") orelse path.len;
            if (end < path.len and path[end] == '[') end += 2;
        }
    }

    fn kind_at(c: *Checker, x: []const u8) ?Arg.Kind {
        if (c.local_refs.get(x)) |l| return l.kind;
        if (future_field(x) != null) return .ref;
        for (c.self.params) |p| {
            if (std.mem.eql(u8, p.name, x)) return if (param_kind(p) == .value) null else param_kind(p);
        }
        if (c.is_static(x)) return .ref;
        if (!std.mem.endsWith(u8, x, "[]")) return null;
        const effects = (c.effects_of(x) catch return null) orelse return null;
        if (has_effect(effects, "refmut")) return .ref_mut;
        if (has_effect(effects, "ref")) return .ref;
        return null;
    }

    // The reference a path goes through: `r` for `r.x`, `c.list` for `c.list.len` when `list` is a reference
    // field, or `t.text` for `t.text[0]` when `text` is static
    fn ref_name(c: *Checker, path: []const u8) ?[]const u8 {
        const x = root(path);
        for (c.self.params) |p| {
            if (std.mem.eql(u8, p.name, x) and param_kind(p) != .value) return x;
        }
        var end = x.len;
        while (true) {
            if (c.local_refs.contains(path[0..end]) or c.is_static(path[0..end])) return path[0..end];
            if (end == path.len) return null;
            end = std.mem.indexOfScalarPos(u8, path, end + 1, '.') orelse path.len;
        }
    }

    fn is_static(c: *Checker, x: []const u8) bool {
        const effects = (c.effects_of(x) catch return false) orelse return false;
        return has_effect(effects, "static");
    }

    // Static data outlives every loan, so a reference to it can stand in for any
    fn lasts(c: *Checker, r: []const u8) bool {
        return c.lasts_within(r, c.local_refs.count() + 1);
    }

    fn lasts_within(c: *Checker, at: []const u8, depth: usize) bool {
        if (is_string(at) or c.is_static(at)) return true;
        if (depth == 0) return false;
        const l = c.local_refs.get(at) orelse return false;
        for (l.targets) |t| {
            if (!c.lasts_within(t, depth - 1)) return false;
        }
        return true;
    }

    fn refs_under(c: *Checker, x: []const u8) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (c.ref_name(x)) |r| if (std.mem.eql(u8, r, x)) try out.append(c.arena, x);
        for (c.local_refs.keys()) |k| {
            if (!std.mem.eql(u8, k, x) and is_under(k, x)) try out.append(c.arena, k);
        }
        if (c.known_by_type(x)) if (c.kind_held(x) != null) {
            if (!contains(out.items, x)) try out.append(c.arena, x);
        } else for (try c.refs_in(x)) |r| {
            if (!contains(out.items, r.path)) try out.append(c.arena, r.path);
        };
        return out.items;
    }

    // `maybe`: there may be none, since it can be null or an item of an empty slice
    const RefField = struct { path: []const u8, kind: Arg.Kind, maybe: bool };

    fn ref_fields(c: *Checker, effects: []const Effect, x: []const u8) Allocator.Error![]const RefField {
        var out: std.ArrayList(RefField) = .empty;
        try c.collect_ref_fields(&out, effects, x, false, &.{});
        return out.items;
    }

    fn collect_ref_fields(
        c: *Checker,
        out: *std.ArrayList(RefField),
        effects: []const Effect,
        x: []const u8,
        may_miss: bool,
        inside: []const []const u8,
    ) Allocator.Error!void {
        const maybe = may_miss or has_effect(effects, "nullable");
        if (has_effect(effects, "ref")) return out.append(c.arena, .{
            .path = x,
            .kind = .ref,
            .maybe = maybe,
        });
        if (has_effect(effects, "refmut")) return out.append(c.arena, .{
            .path = x,
            .kind = .ref_mut,
            .maybe = maybe,
        });
        if (has_effect(effects, "static")) return;
        for (effects) |e| {
            const name = if (!std.mem.eql(u8, e.name, "own")) e.name else if (e.args.len == 1) std.mem.trimStart(
                u8,
                e.args[0],
                "*",
            ) else continue;
            if (std.mem.startsWith(u8, name, future_type)) {
                try c.collect_lent(out, name, x, inside);
                continue;
            }
            const plain = try c.arena.dupe(Effect, &.{.{ .name = name }});
            if (try c.element_effects(plain)) |items| {
                try c.collect_ref_fields(
                    out,
                    items,
                    try c.print("{s}[]", .{x}),
                    maybe or std.mem.startsWith(u8, name, "[]"),
                    inside,
                );
                continue;
            }
            if (contains(inside, name)) continue;
            const deeper = try std.mem.concat(c.arena, []const u8, &.{ inside, &.{name} });
            for (c.structs) |st| {
                if (!std.mem.eql(u8, st.name, name)) continue;
                for (st.fields) |field| try c.collect_ref_fields(
                    out,
                    field.effects,
                    try c.print("{s}.{s}", .{ x, field.name }),
                    maybe,
                    deeper,
                );
            }
        }
    }

    // What a future borrows is what its call was given
    fn collect_lent(c: *Checker, out: *std.ArrayList(RefField), future: []const u8, x: []const u8, inside: []const []const u8) Allocator.Error!void {
        const started = c.find_fn(future[future_type.len .. future.len - 1]) orelse return;
        for (started.params) |p| {
            const to = try pointee(c.arena, p.effects);
            var held: std.ArrayList(RefField) = .empty;
            try c.collect_ref_fields(&held, to orelse p.effects, p.name, false, inside);
            var changes = param_kind(p) == .ref_mut;
            for (held.items) |r| changes = changes or r.kind == .ref_mut;
            for ([_][]const u8{ lent_field, held_field, changed_field }, [_]bool{ to != null, held.items.len > 0, changes }) |field, there| {
                if (there) try out.append(c.arena, .{
                    .path = try c.print("{s}{s}{s}", .{ x, field, p.name }),
                    .kind = .ref,
                    .maybe = true,
                });
            }
        }
    }

    fn passed_kind(c: *Checker, a: Arg) Arg.Kind {
        return switch (a) {
            .value => |x| c.kind_of_ref(x) orelse .value,
            else => std.meta.activeTag(a),
        };
    }

    fn describe(c: *Checker, a: Arg) Allocator.Error![]const u8 {
        if (a == .value) if (c.ref_kind(a.name())) |kind| {
            return c.print("`{s}`, a `{s}` reference", .{ a.name(), if (kind == .ref) "&" else "&mut" });
        };
        return c.print("`{f}`", .{a});
    }

    fn check_error_handling(c: *Checker, callee: *const FnDecl, on_error: syntax.OnError) Allocator.Error!void {
        switch (on_error) {
            .cannot_fail => if (callee.can_fail()) {
                try c.report(
                    try c.print("`{s}` can fail, but its error is not handled", .{callee.name}),
                    try c.print("use `try {s}{s}` or add a `catch`", .{ callee.name, if (callee.builtin == null) "(...)" else "" }),
                );
            },
            .propagate, .handle, .replace, .cases => if (!callee.can_fail()) {
                try c.report(try c.print("`{s}` cannot fail", .{callee.name}), "remove the `try` or `catch`");
            } else if (on_error == .propagate and !c.self.can_fail()) {
                try c.report(
                    try c.print("`try` passes the error on, but `{s}` cannot fail", .{c.self.name}),
                    "mark its return with `!`, e.g. `-> !void`",
                );
            },
        }
    }

    fn require_live(c: *Checker, env: Env, x: []const u8, action: []const u8) Allocator.Error!void {
        try c.require_state(env, x, action, false);
    }

    fn require_state(c: *Checker, env: Env, x: []const u8, action: []const u8, writing: bool) Allocator.Error!void {
        for (try c.keys(env, x, true)) |k| {
            var s = env.get(k).?;
            if (writing and std.mem.eql(u8, k, x)) s.set.remove(.undefined);
            if (s.is_exactly(.live) or s.set.count() == 0) continue;
            // Null only reaches where it's allowed, which the type system makes sure of
            if (live_or_null(s)) continue;
            if (s.set.contains(.undefined)) {
                const items = k[0 .. k.len - 2];
                try c.report(
                    try c.print("{s} needs every item of `{s}` to be written, but some may not be yet", .{ action, items }),
                    try c.print("a new slice's items start undefined; write them all first, e.g. `for ({s}) |&mut x| {{ x.* = 0; }}`", .{items}),
                );
                continue;
            }
            try c.report(
                try c.print("{s} needs `{s}` to be Live, but it may be {f}", .{ action, k, c.on_any_path(k, s) }),
                if (s.set.contains(.changed)) try c.print(
                    "a value sharing `{s}` was written to, and after that only it can be used",
                    .{k},
                ) else null,
            );
        }
    }

    fn on_any_path(c: *Checker, x: []const u8, s: StateSet) StateSet {
        var out = s;
        for (c.here) |env| {
            if (env.get(x)) |other| out = out.merge(other);
        }
        return out;
    }

    fn check_destroy(c: *Checker, env: Env, x: []const u8) Allocator.Error!void {
        for (try c.keys(env, x, true)) |k| {
            const s = env.get(k).?;
            if (std.mem.eql(u8, k, x) or !is_under(k, x)) {
                if (!s.is_exactly(.live)) try c.report(try c.print(
                    "destroying it needs `{s}` to be Live, but it may be {f}",
                    .{ k, c.on_any_path(k, s) },
                ), null);
            } else if (s.set.contains(.live) and std.mem.eql(u8, k[x.len..], "[]")) {
                try c.report(
                    try c.print("freeing `{s}` gives back only its memory, so its items may leak", .{x}),
                    // A container's copy for items that need cleanup is checked once the program calls it
                    if (std.mem.startsWith(u8, c.self.name, "std."))
                        try c.print("the program calls `{s}` with items that need cleanup, so they must be taken out first", .{c.self.name})
                    else
                        try c.print("consume them first, e.g. `for ({s}) |item| {{ ... }}`", .{x}),
                );
            } else if (s.set.contains(.live)) {
                try c.report(
                    try c.print("destroying `{s}` frees only its memory, so `{s}` may leak", .{ x, k }),
                    try c.print("free `{s}` before destroying `{s}`", .{ k, x }),
                );
            }
        }
    }

    fn merge(c: *Checker, a: Paths, b: Paths) Allocator.Error!Paths {
        var out: std.ArrayList(Env) = .empty;
        for ([_]Paths{ a, b }) |paths| for (paths) |env| {
            for (out.items) |*o| {
                if (o.same_shares(env)) break try c.merge_states(o, env);
            } else try out.append(c.arena, try env.clone(c.arena));
        };
        return out.items;
    }

    fn merge_states(c: *Checker, out: *Env, other: Env) Allocator.Error!void {
        var it = other.iterator();
        while (it.next()) |entry| {
            const x = entry.key_ptr.*;
            const s = entry.value_ptr.*;
            try out.put(c.arena, x, if (out.get(x)) |mine| mine.merge(s) else s);
        }
    }

    fn check_success_exit(c: *Checker, env: Env) Allocator.Error!void {
        const same_on_every_path = "it must end in the same state on every path";
        for (c.self.params) |p| {
            var owned = try c.leaves(p.effects, p.name);
            if (c.frees_itself(p)) owned = try without(c.arena, owned, p.name);
            if (owned.len == 0) continue;
            var s: StateSet = .{ .set = .empty };
            for (owned) |k| s = s.merge(try c.group_state(env, k));
            // A path where it's null has nothing to keep, free or move
            s.set.remove(.null);
            if (s.set.count() == 0) continue;
            // Freeing some of what it holds and giving back the rest still gives something back
            const parts_moved = s.set.count() == 2 and s.set.contains(.freed) and s.set.contains(.moved);
            const fit = if (parts_moved) "moves" else fitting_effect(s);
            if (ownership(p)) |declared| {
                if (fit == null or !std.mem.eql(u8, fit.?, declared)) {
                    try c.report(
                        try c.print("`{s}` is declared `{s}` but is {f} at exit", .{ p.name, declared, s }),
                        if (fit) |e| try c.print("change it to `{s}`", .{e}) else same_on_every_path,
                    );
                }
            } else {
                try c.report(
                    try c.print("owned parameter `{s}` has no ownership effect", .{p.name}),
                    if (fit) |e| try c.print("add `{s}` to `{s}`", .{ e, p.name }) else same_on_every_path,
                );
            }
        }
        // One report per value, however many hold it; a parameter's holders are checked above
        var done: std.ArrayList([]const u8) = .empty;
        var it = env.iterator();
        while (it.next()) |entry| {
            const x = entry.key_ptr.*;
            if (contains(done.items, x)) continue;
            const members = try c.group(env, x);
            try done.appendSlice(c.arena, members);
            if (any_param(c.self, members)) continue;
            // Named after a holder the code names, rather than a call's temporary
            const shown = for (members) |m| {
                if (std.mem.indexOfAny(u8, m, "( {") == null) break m;
            } else x;
            if ((try c.group_state(env, x)).set.contains(.live)) {
                try c.report_at(
                    c.place orelse c.self.declared(root(shown)),
                    try c.print("`{s}` may still be Live at exit, so it leaks", .{shown}),
                    try c.print("free `{s}` on every path", .{shown}),
                );
            }
        }
    }
};

fn mentions(s: Stmt, x: []const u8) bool {
    return switch (s) {
        .read, .write, .reassign, .build, .ret_value, .none, .fill => |y| overlaps(x, y),
        .capture, .unwrap => |cp| overlaps(x, cp.source),
        .share => |sh| overlaps(x, sh.name) or overlaps(x, sh.source),
        .borrow => |b| overlaps(x, b.target),
        .variant => |v| overlaps(x, v.path),
        .call => |call| call_mentions(call, x),
        .let_call => |let| call_mentions(let.call, x),
        .if_else => |b| block_mentions(b.then_body, x) or block_mentions(b.else_body, x),
        .loop => |l| block_mentions(l.condition, x) or block_mentions(l.body, x),
        .at, .ret, .ret_computed, .ret_error, .ret_caught, .loop_break, .loop_continue, .evaluate, .choose, .undefined => false,
    };
}

fn call_mentions(call: Call, x: []const u8) bool {
    for (call.args) |a| {
        if (overlaps(x, a.name())) return true;
    }
    return switch (call.on_error) {
        .cannot_fail, .propagate => false,
        .handle => |handler| block_mentions(handler, x),
        .replace => |replacement| if (replacement) |r| call_mentions(r.*, x) else false,
        .cases => |cases| for (cases) |case| {
            if (block_mentions(case.body, x)) break true;
        } else false,
    };
}

fn block_mentions(stmts: []const Stmt, x: []const u8) bool {
    for (stmts) |s| {
        if (mentions(s, x)) return true;
    }
    return false;
}

fn block_declares(stmts: []const Stmt, x: []const u8) bool {
    for (stmts) |s| {
        switch (s) {
            .borrow => |b| if (std.mem.eql(u8, b.ref, x)) return true,
            .let_call => |let| if (std.mem.eql(u8, let.name, x)) return true,
            .share => |sh| if (std.mem.eql(u8, sh.name, x)) return true,
            .capture, .unwrap => |cp| if (std.mem.eql(u8, cp.name, x)) return true,
            .if_else => |b| if (block_declares(b.then_body, x) or block_declares(b.else_body, x)) return true,
            .loop => |l| if (block_declares(l.body, x)) return true,
            else => {},
        }
    }
    return false;
}

fn rebinds(env: Env, x: []const u8) ?Rebinding {
    const r = env.rebinding orelse return null;
    return if (is_under(x, r.name)) r else null;
}

fn live_or_null(s: StateSet) bool {
    var rest = s;
    rest.set.remove(.live);
    rest.set.remove(.null);
    return rest.set.count() == 0;
}

fn same_paths(a: Paths, b: Paths) bool {
    if (a.len != b.len) return false;
    for (a) |x| {
        for (b) |y| {
            if (x.same_shares(y) and same(x, y)) break;
        } else return false;
    }
    return true;
}

fn same(a: Env, b: Env) bool {
    if (a.count() != b.count()) return false;
    var it = a.iterator();
    while (it.next()) |e| {
        const other = b.get(e.key_ptr.*) orelse return false;
        if (!other.set.eql(e.value_ptr.set)) return false;
    }
    return true;
}

// The owned value `x` is a field of, like `bar` for `bar.x` when `bar` is `own<Bar>`
fn owned_around(env: Env, x: []const u8) ?[]const u8 {
    for (env.keys()) |k| {
        if (!std.mem.eql(u8, k, x) and is_under(x, k)) return k;
    }
    return null;
}

fn any_param(f: *const FnDecl, names: []const []const u8) bool {
    for (names) |x| {
        if (is_param(f, root(x))) return true;
    }
    return false;
}

fn without(arena: Allocator, names: []const []const u8, x: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (names) |n| {
        if (!std.mem.eql(u8, n, x)) try out.append(arena, n);
    }
    return out.items;
}

fn contains(names: []const []const u8, x: []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, x)) return true;
    }
    return false;
}

fn is_string(x: []const u8) bool {
    return x.len > 0 and x[0] == '"';
}

fn is_param(f: *const FnDecl, x: []const u8) bool {
    for (f.params) |p| {
        if (std.mem.eql(u8, p.name, x)) return true;
    }
    return false;
}

fn joined(arena: Allocator, a: []const []const u8, b: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, a);
    for (b) |x| if (!contains(out.items, x)) try out.append(arena, x);
    return out.items;
}

// `Node` for `&Node`
fn pointee(arena: Allocator, effects: []const Effect) Allocator.Error!?[]const Effect {
    for ([_][]const u8{ "ref", "refmut" }) |wrapper| if (find_effect(effects, wrapper)) |e| {
        if (e.args.len == 1) return try arena.dupe(Effect, &.{.{ .name = std.mem.trimStart(u8, e.args[0], "*") }});
    };
    return null;
}

// A `&[]Point` can point at a `[4]Point`
fn same_items(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    if (!std.mem.startsWith(u8, a, "[") or !std.mem.startsWith(u8, b, "[")) return false;
    const of_a = a[std.mem.indexOfScalar(u8, a, ']') orelse return false ..];
    return std.mem.eql(u8, of_a, b[std.mem.indexOfScalar(u8, b, ']') orelse return false ..]);
}

// `l.buffer[]` is how a list keeps its items, so it's shown as `l`
fn short_name(path: []const u8) []const u8 {
    const x = path[0 .. path.len - if (future_field(path)) |field| field.len else 0];
    const items = std.mem.indexOf(u8, x, "[]") orelse return x;
    if (root(x).len == x.len) return x;
    return x[0 .. std.mem.lastIndexOfScalar(u8, x[0..items], '.') orelse return x];
}

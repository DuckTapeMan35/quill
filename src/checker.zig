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

const Allocator = std.mem.Allocator;
const Effect = syntax.Effect;
const Param = syntax.Param;
const Arg = syntax.Arg;
const Call = syntax.Call;
const Stmt = syntax.Stmt;
const FnDecl = syntax.FnDecl;
const StructDecl = syntax.StructDecl;
const StateSet = states.StateSet;

pub const Diagnostic = struct {
    where: []const u8, // "fn caller", "struct Bar"
    message: []const u8,
    help: ?[]const u8 = null,

    pub fn format(d: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("error: ");
        try syntax.write_shown(w, d.message);
        try w.print("\n  --> in {s}", .{d.where});
        if (d.help) |help| {
            try w.writeAll("\n  = help: ");
            try syntax.write_shown(w, help);
        }
    }
};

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

const Rebinding = struct { name: []const u8, keeps: bool };

const LoopExits = struct { breaks: Paths = &.{}, continues: Paths = &.{}, takes: []const []const u8 = &.{} };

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

const future_type = "std.io.Future(";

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

fn from_index(f: *const FnDecl) ?usize {
    const from = find_effect(f.returns, "from") orelse return null;
    for (f.params, 0..) |p, i| {
        if (std.mem.eql(u8, p.name, from.args[0])) return i;
    }
    return null;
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
    const fns = try defined_calls.work_out(arena, written);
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
    return diagnostics.items;
}

const Checker = struct {
    arena: Allocator,
    structs: []const StructDecl,
    fns: []const FnDecl,
    self: *const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
    local_refs: std.array_hash_map.String(LocalRef) = .empty,
    here: Paths = &.{}, // every path reaching the statement being checked
    remaining: std.ArrayList([]const Stmt) = .empty, // per enclosing block, from the statement being checked on
    muted: bool = false, // while a loop's passes are repeated to find its fixpoint
    loops: std.ArrayList(LoopExits) = .empty,

    fn print(c: *Checker, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(c.arena, fmt, args);
    }

    fn report(c: *Checker, message: []const u8, help: ?[]const u8) Allocator.Error!void {
        if (c.muted) return;
        const where = try c.print("fn {s}", .{c.self.name});
        for (c.diagnostics.items) |d| {
            if (std.mem.eql(u8, d.where, where) and std.mem.eql(u8, d.message, message)) return;
        }
        try c.diagnostics.append(c.arena, .{ .where = where, .message = message, .help = help });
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
            if (from_index(f)) |i| for (try c.refs_under(x)) |k| {
                const from = f.params[i].name;
                if (c.lends_from(k, from)) continue;
                const what = k[x.len + 1 ..];
                try c.report(
                    if (std.mem.eql(u8, what, syntax.allocator_state))
                        try c.print("the returned allocator doesn't borrow from `{s}`, but `{s}` returns one from `{s}`", .{ from, f.name, from })
                    else
                        try c.print("the returned `{s}` doesn't borrow from `{s}`, but `{s}` returns a reference from `{s}`", .{ what, from, f.name, from }),
                    null,
                );
            };
        }
        try c.check_success_exit(env);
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
        if (fields.len > 0) try c.check_borrows_from(x, r);
    }

    fn check_borrows_from(c: *Checker, x: []const u8, r: []const u8) Allocator.Error!void {
        const f = c.self;
        const from = f.params[from_index(f) orelse return].name;
        if (c.lasts(r)) return;
        if (std.mem.eql(u8, r, from) or (c.local_refs.contains(r) and c.lends_from(r, from))) return;
        try c.report(
            try c.print("`{s}` doesn't borrow from `{s}`, but `{s}` returns a reference from `{s}`", .{ x, from, f.name, from }),
            null,
        );
    }

    fn check_signature(c: *Checker) Allocator.Error!void {
        const f = c.self;
        const refs = try c.ref_fields(f.returns, "result");
        if (refs.len == 0) return;
        var kind: Arg.Kind = .ref;
        for (refs) |r| {
            if (r.kind == .ref_mut) kind = .ref_mut;
        }
        const help = "name the reference parameter it borrows from, e.g. `-> &Item from<list>`";
        const from = find_effect(f.returns, "from") orelse {
            if (has_effect(f.returns, syntax.allocator_type)) return c.report(
                try c.print("`{s}` returns an allocator, which refers to what allocates, but doesn't say what it borrows from", .{f.name}),
                "name the reference parameter it borrows from, or return `static<Allocator>` for one that's there for the whole run",
            );
            const what = if (return_kind(f) != null) "a reference" else "a struct holding a reference";
            return c.report(try c.print("`{s}` returns {s} but doesn't say what it borrows from", .{ f.name, what }), help);
        };
        const i = from_index(f) orelse {
            return c.report(try c.print("`from<{s}>` names no parameter of `{s}`", .{ from.args[0], f.name }), help);
        };
        const p = f.params[i];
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
            .evaluate, .choose => {},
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
                } else try c.check_borrow(&env, .{ .ref = u.name, .target = u.source, .exclusive = u.kind == .ref_mut });
            },
            // On the path where `x` is null, nothing in it needs consuming
            .none => |x| {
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
                return c.merge(try c.check_block(start, branches.then_body), try c.check_block(start, branches.else_body));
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
                try c.check_running(env, try c.print("`return error.{s}`", .{name}), null);
                if (!c.self.can_fail()) {
                    try c.report(
                        try c.print("`return error.{s}` in a function that cannot fail", .{name}),
                        "mark its return with `!`, e.g. `-> !void`",
                    );
                }
                return &.{};
            },
            .ret_caught => |caught| {
                try c.check_running(env, "returning the error", null);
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
        for (refs) |k| {
            const to = try c.print("{s}{s}", .{ sh.name, k[sh.source.len..] });
            try c.bind(env.*, to, c.ref_kind(k).?, k);
        }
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

    // Each pass, `|file|` takes the next item, and `|&item|` or `|&mut item|` lends it. Which item is
    // never known, so lending one lends all of them, and the items not taken yet wait for later passes.
    fn check_capture(c: *Checker, env: *Env, cp: Stmt.Capture) Allocator.Error!void {
        c.forget_refs(env.*, cp.name);
        const items = try c.print("{s}[]", .{cp.source});
        // `|r|` copies a reference, which points where the item does
        if (c.kind_at(items) != null) {
            if (cp.kind != .value) return c.report(
                try c.print("the items of `{s}` are references, so they're taken as they are", .{cp.source}),
                try c.print("write `|{s}|`", .{cp.name}),
            );
            return c.bind(env.*, cp.name, c.ref_kind(items).?, items);
        }
        if (cp.kind == .value) {
            try c.require_live(env.*, items, try c.print("taking an item of `{s}`", .{cp.source}));
            const owned = try c.keys(env.*, items, false);
            if (owned.len == 0 and c.ref_kind(cp.source) != null) if (try c.effects_of(items)) |effects| {
                if ((try c.leaves(effects, "item")).len > 0) try c.report(
                    try c.print("can't take the items of `{s}`, which is only borrowed", .{cp.source}),
                    "lend them with `|&item|` or `|&mut item|`",
                );
            };
            for (owned) |k| try env.put(c.arena, try c.print("{s}{s}", .{ cp.name, k[items.len..] }), .just(.live));
            return;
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
        try c.check_loans(cp.source, exclusive, try c.print("lend the items of `{s}` with `&mut`", .{cp.source}));
        if (exclusive) try c.change(env, cp.source);
        try c.bind(env.*, cp.name, cp.kind, cp.source);
    }

    // Declaring `x` again, as each pass of a loop does, ends what its old references borrowed. Pointing
    // it elsewhere on only some paths doesn't: on the others it still points there.
    fn forget_refs(c: *Checker, env: Env, x: []const u8) void {
        if (rebinds(env, x)) |r| if (r.keeps) return;
        // Each item of `.{ &a, &b }` adds to what `x[]` may point at
        if (std.mem.endsWith(u8, x, "[]")) return;
        var i: usize = 0;
        while (i < c.local_refs.count()) {
            if (is_under(c.local_refs.keys()[i], x)) c.local_refs.swapRemoveAt(i) else i += 1;
        }
    }

    fn bind(c: *Checker, env: Env, name: []const u8, kind: Arg.Kind, target: []const u8) Allocator.Error!void {
        const adds = std.mem.endsWith(u8, name, "[]") or if (rebinds(env, name)) |r| r.keeps else false;
        if (adds) if (c.local_refs.getPtr(name)) |old| {
            if (!contains(old.targets, target)) old.targets = try std.mem.concat(c.arena, []const u8, &.{ old.targets, &.{target} });
            if (kind == .ref_mut) old.kind = .ref_mut;
            return;
        };
        try c.local_refs.put(c.arena, name, .{
            .kind = kind,
            .targets = try c.arena.dupe([]const u8, &.{target}),
        });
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
        try c.check_loans(x, true, try c.print("write `{s}`", .{root(x)}));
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
        var top = try c.one(entry);
        while (true) {
            const next = try c.merge(top, (try c.loop_pass(top, l, entry)).next);
            if (same_paths(next, top)) break;
            top = next;
        }
        c.muted = was_muted;
        const pass = try c.loop_pass(top, l, entry);
        // The loop ends when the condition is false, or at a `break`
        const exits = try c.merge(try c.check_block(top, l.condition), pass.broken);
        var out: std.ArrayList(Env) = .empty;
        for (exits) |e| {
            var exit = e;
            // Every item was taken by some pass
            for (l.takes) |source| try c.consume(&exit, try c.print("{s}[]", .{source}), .moved);
            try out.append(c.arena, exit);
        }
        return out.items;
    }

    const Pass = struct { next: Paths, broken: Paths };

    // `continue` goes on to the next pass like the end of the body does
    fn loop_pass(c: *Checker, top: Paths, l: Stmt.Loop, entry: Env) Allocator.Error!Pass {
        try c.loops.append(c.arena, .{ .takes = l.takes });
        const end = try c.check_block(try c.check_block(top, l.condition), l.body);
        const exits = c.loops.pop().?;
        return .{
            .next = try c.leave_body(try c.merge(end, exits.continues), entry),
            .broken = try c.leave_body(exits.breaks, entry),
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
                try c.report(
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
                for (try c.leaves(f.returns, x)) |k| try env.put(c.arena, k, .just(.live));
                try c.not_held(&env, f.returns, x);
            };
            if (callee) |f| if (f.builtin) |b| if (b == .alloc and !std.mem.eql(u8, call.args[1].name(), "0")) {
                try env.put(c.arena, try c.print("{s}[]", .{x}), .just(.undefined));
            };
            if (callee) |f| if (from_index(f)) |i| if (i < call.args.len) {
                for (try c.ref_fields(f.returns, x)) |r| {
                    try c.bind(env, r.path, r.kind, call.args[i].name());
                    // Only an arena's allocator makes a `&mut`, and what it points to is new
                    if (f.builtin != null and r.kind == .ref_mut) c.local_refs.getPtr(r.path).?.fresh = true;
                }
            };
        }
        env.rebinding = null;
        switch (call.on_error) {
            // On error this function exits and is rolled back too, which a call still running can't be
            .cannot_fail => return c.one(env),
            .propagate => {
                const shown = if (std.mem.startsWith(u8, call.func, "std.io.Io.")) try c.print(
                    "io.{s}",
                    .{call.func["std.io.Io.".len .. std.mem.indexOfScalar(u8, call.func, '(') orelse call.func.len]},
                ) else call.func;
                try c.check_running(env, try c.print("`try {s}(...)`", .{shown}), declares);
                return c.one(env);
            },
            .handle => |handler| {
                const after_handler = try c.check_block(try c.one(before), handler);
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
                return c.merge(try c.one(env), try c.check_call(before, r.*, declares));
            },
            // Each arm starts from the state before the call, like a `catch` block
            .cases => |cases| {
                var out = try c.one(env);
                for (cases) |case| {
                    const after = try c.check_block(try c.one(before), case.body);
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

    // A call started with `io.async` and still running when this one fails couldn't be undone with it.
    // What the failing call would have declared isn't there when it fails.
    fn check_running(c: *Checker, env: Env, how: []const u8, declared: ?[]const u8) Allocator.Error!void {
        for (env.keys()) |k| {
            if (declared) |x| if (std.mem.eql(u8, k, x)) continue;
            if (!env.get(k).?.set.contains(.live)) continue;
            const effects = try c.effects_of(k) orelse continue;
            const owned = find_effect(effects, "own") orelse continue;
            if (owned.args.len != 1 or !std.mem.startsWith(u8, owned.args[0], future_type)) continue;
            try c.report(
                try c.print("{s} can fail while `{s}` is running, and a call started on its own can't be undone yet", .{ how, k }),
                try c.print("await or cancel `{s}` before anything that can fail", .{k}),
            );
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
            try c.check_loans(x, exclusive, try c.print("pass `{f}` to `{s}`", .{ a, callee.name }));
        }
        return callee;
    }

    // Two copies of an i64, or two `&` borrows, are fine
    fn check_aliasing(c: *Checker, env: Env, callee: *const FnDecl, args: []const Arg) Allocator.Error!void {
        for (args, 0..) |a, i| {
            for (args[i + 1 ..]) |b| {
                if (!c.same_value(a.name(), b.name()) or computed(a.name()) or computed(b.name())) continue;
                if (!try c.exclusive_use(env, a) and !try c.exclusive_use(env, b)) continue;
                try c.report(
                    try c.print("`{s}` is passed to `{s}` twice, as `{f}` and `{f}`", .{ a.name(), callee.name, a, b }),
                    try c.print("a `&mut` borrow or an owned value given whole must be the only use of `{s}` in a call", .{a.name()}),
                );
            }
        }
    }

    // `list` and what `list.at(1)` gave, which points into it
    fn same_value(c: *Checker, a: []const u8, b: []const u8) bool {
        if (overlaps(a, b)) return true;
        for ([_][2][]const u8{ .{ a, b }, .{ b, a } }) |pair| {
            if (c.local_refs.contains(pair[0]) and c.borrows_from(pair[0], root(pair[1]))) return true;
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
        if (!exclusive) return;
        const x = root(path);
        var it = c.local_refs.iterator();
        while (it.next()) |entry| {
            const r = entry.key_ptr.*;
            if (!c.borrows_from(r, x) or !c.used_from_here(r)) continue;
            try c.report(
                try c.print("can't {s} while `{s}` borrows it{s}", .{ op, r, if (entry.value_ptr.kind == .ref_mut) " with `&mut`" else "" }),
                try c.print("`{s}` is used later; this is allowed after its last use", .{r}),
            );
        }
        try c.check_through(path, op);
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
                if (contains(via.items, r) or is_under(r, x) or c.borrows_from(r, x)) continue;
                if (!c.borrows_from(r, target) or !c.used_from_here(r)) continue;
                try c.report(
                    try c.print("can't {s} while `{s}` borrows `{s}`", .{ op, r, root(target) }),
                    try c.print("`{s}` is used later, and this can change `{s}` through `{s}`", .{ r, root(target), through }),
                );
            }
        }
    }

    // What's returned must borrow `x` through references alone: through a local value holding one, like an
    // allocator of a buffer declared here, it would point into this call's frame
    fn lends_from(c: *Checker, r: []const u8, x: []const u8) bool {
        for (c.local_refs.get(r).?.targets) |target| {
            if (c.reaches_through_refs(target, x, c.local_refs.count())) return true;
        }
        return false;
    }

    fn reaches_through_refs(c: *Checker, target: []const u8, x: []const u8, depth: usize) bool {
        if (is_under(target, x)) return true;
        if (depth == 0) return false;
        var it = c.local_refs.iterator();
        while (it.next()) |e| {
            if (!is_under(target, e.key_ptr.*)) continue;
            for (e.value_ptr.targets) |t| {
                if (c.reaches_through_refs(t, x, depth - 1)) return true;
            }
        }
        return false;
    }

    fn borrows_from(c: *Checker, r: []const u8, x: []const u8) bool {
        for (c.local_refs.get(r).?.targets) |target| {
            if (c.reaches(target, x, c.local_refs.count())) return true;
        }
        return false;
    }

    fn reaches(c: *Checker, target: []const u8, x: []const u8, depth: usize) bool {
        if (is_under(target, x)) return true;
        if (depth == 0) return false;
        var it = c.local_refs.iterator();
        while (it.next()) |e| {
            if (!overlaps(e.key_ptr.*, target)) continue;
            for (e.value_ptr.targets) |t| {
                if (c.reaches(t, x, depth - 1)) return true;
            }
        }
        return false;
    }

    // In outer blocks the first statement is the one containing this point, so it only counts in the innermost
    fn used_from_here(c: *Checker, r: []const u8) bool {
        const blocks = c.remaining.items;
        for (blocks, 0..) |stmts, depth| {
            const innermost = depth + 1 == blocks.len;
            // A loop around this point runs again, so everything in it is later too,
            // unless `r` is declared afresh in each pass
            if (!innermost and stmts[0] == .loop) {
                if (!block_declares(stmts[0].loop.body, r) and mentions(stmts[0], r)) return true;
            }
            const from: usize = if (innermost) 0 else 1;
            for (stmts[from..]) |s| {
                if (mentions(s, r)) return true;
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
            for (try c.leaves(f.effects, try c.print("{s}.{s}", .{ x, f.name }))) |k| try env.put(c.arena, k, state);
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
        var parts = std.mem.splitScalar(u8, x, '.');
        const first = parts.first();
        const name = root(first);
        var effects: []const Effect = for (c.self.params) |p| {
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
        return out.items;
    }

    const RefField = struct { path: []const u8, kind: Arg.Kind };

    fn ref_fields(c: *Checker, effects: []const Effect, x: []const u8) Allocator.Error![]const RefField {
        var out: std.ArrayList(RefField) = .empty;
        try c.collect_ref_fields(&out, effects, x);
        return out.items;
    }

    fn collect_ref_fields(c: *Checker, out: *std.ArrayList(RefField), effects: []const Effect, x: []const u8) Allocator.Error!void {
        if (has_effect(effects, "ref")) return out.append(
            c.arena,
            .{ .path = x, .kind = .ref },
        );
        if (has_effect(effects, "refmut")) return out.append(
            c.arena,
            .{ .path = x, .kind = .ref_mut },
        );
        if (has_effect(effects, "own")) return;
        for (effects) |e| {
            for (c.structs) |st| {
                if (!std.mem.eql(u8, st.name, e.name)) continue;
                for (st.fields) |field| try c.collect_ref_fields(
                    out,
                    field.effects,
                    try c.print("{s}.{s}", .{ x, field.name }),
                );
            }
        }
    }

    fn passed_kind(c: *Checker, a: Arg) Arg.Kind {
        return switch (a) {
            .value => |x| c.kind_at(x) orelse .value,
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
                if (s.set.contains(.changed)) try c.print("a value sharing `{s}` was written to, and after that only it can be used", .{k}) else null,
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
                try c.report(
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
        .ret, .ret_computed, .ret_error, .ret_caught, .loop_break, .loop_continue, .evaluate, .choose, .undefined => false,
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

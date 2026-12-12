const std = @import("std");
const syntax = @import("syntax.zig");
const states = @import("states.zig");
const io = @import("io.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Arg = syntax.Arg;
const Effect = syntax.Effect;
const Param = syntax.Param;
const Call = syntax.Call;
const Stmt = syntax.Stmt;
const FnDecl = syntax.FnDecl;
const StructDecl = syntax.StructDecl;
const StateSet = states.StateSet;

pub const Diagnostic = struct {
    where: []const u8,
    message: []const u8,
    help: ?[]const u8 = null,

    pub fn format(d: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("error: {s}\n  --> in {s}", .{ d.message, d.where });
        if (d.help) |help| try w.print("\n  = help: {s}", .{help});
    }
};

const Env = std.array_hash_map.String(StateSet);

const LocalRef = struct { kind: Arg.Kind, target: []const u8 };

const LoopExits = struct { breaks: ?Env = null, continues: ?Env = null, takes: []const []const u8 = &.{} };

const Link = struct { name: []const u8, source: []const u8 };

fn find_effect(effects: []const Effect, name: []const u8) ?Effect {
    for (effects) |e| {
        if (std.mem.eql(u8, e.name, name)) return e;
    }
    return null;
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
    return k.len > x.len and std.mem.startsWith(u8, k, x) and (k[x.len] == '.' or k[x.len] == '[');
}

fn overlaps(a: []const u8, b: []const u8) bool {
    return is_under(a, b) or is_under(b, a);
}

fn root(x: []const u8) []const u8 {
    if (x.len == 0 or x[0] == '.') return x;
    for (x) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "_.[]*", ch) == null) return x;
    }
    return x[0 .. std.mem.indexOfAny(u8, x, ".[") orelse x.len];
}

fn param_kind(p: Param) Arg.Kind {
    if (has_effect(p.effects, "ref")) return .ref;
    if (has_effect(p.effects, "refmut")) return .ref_mut;
    return .value;
}

fn why_passed(p: Param, owned: bool) []const u8 {
    if (has_effect(p.effects, "ref")) return "only reads it";
    if (has_effect(p.effects, "refmut")) return "may change it";
    if (owned) return "takes ownership of it";
    return "takes it by value";
}

fn return_kind(f: *const FnDecl) ?Arg.Kind {
    if (has_effect(f.returns, "ref")) return .ref;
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

pub fn check_program(arena: Allocator, structs: []const StructDecl, fns: []const FnDecl) Allocator.Error![]Diagnostic {
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    try types.check(arena, structs, fns, &diagnostics);
    for (fns) |*f| {
        var c: Checker = .{
            .arena = arena,
            .structs = structs,
            .fns = fns,
            .self = f,
            .diagnostics = &diagnostics,
        };
        try c.check_signature();
        if (f.body != null) {
            try c.check_fn();
            try io.check(arena, fns, f, &diagnostics);
        }
    }
    return diagnostics.items;
}

const RefField = struct { path: []const u8, kind: Arg.Kind };

const Checker = struct {
    arena: Allocator,
    structs: []const StructDecl,
    fns: []const FnDecl,
    self: *const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
    local_refs: std.array_hash_map.String(LocalRef) = .empty,
    shares: std.ArrayList(Link) = .empty,
    remaining: std.ArrayList([]const Stmt) = .empty,
    muted: bool = false,
    loops: std.ArrayList(LoopExits) = .empty,

    fn print(c: *Checker, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(c.arena, fmt, args);
    }

    fn report(c: *Checker, message: []const u8, help: ?[]const u8) Allocator.Error!void {
        if (c.muted) return;
        try c.diagnostics.append(c.arena, .{
            .where = try c.print("fn {s}", .{c.self.name}),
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
        if (c.ref_kind(x)) |held| {
            const want = return_kind(f) orelse {
                return c.report(try c.print("`{s}` is a reference, but `{s}` doesn't return one", .{ x, f.name }), null);
            };
            if (held != want) {
                try c.report(
                    try c.print("`{s}` returns `{s}`, but `{s}` is a `{s}` reference", .{ f.name, ref_text(want), x, ref_text(held) }),
                    if (want == .ref) "borrow it with `&` first" else null,
                );
            }
            if (from_index(f)) |i| {
                const from = f.params[i].name;
                const borrows = std.mem.eql(u8, x, from) or (c.local_refs.contains(x) and c.borrows_from(x, from));
                if (!borrows) {
                    try c.report(
                        try c.print("`{s}` doesn't borrow from `{s}`, but `{s}` returns a reference from `{s}`", .{ x, from, f.name, from }),
                        null,
                    );
                }
            }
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
                if (c.borrows_from(k, from)) continue;
                try c.report(
                    try c.print(
                        "the returned `{s}` doesn't borrow from `{s}`, but `{s}` returns a reference from `{s}`",
                        .{ k[x.len + 1 ..], from, f.name, from },
                    ),
                    null,
                );
            };
        }
        try c.check_success_exit(env);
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
            const what = if (return_kind(f) != null) "a reference" else "a struct holding a reference";
            return c.report(try c.print("`{s}` returns {s} but doesn't say what it borrows from", .{ f.name, what }), help);
        };
        const i = from_index(f) orelse {
            return c.report(try c.print("`from<{s}>` names no parameter of `{s}`", .{ from.args[0], f.name }), help);
        };
        const p = f.params[i];
        switch (param_kind(p)) {
            .value => try c.report(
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
            for (try c.leaves(p.effects, p.name)) |k| try env.put(c.arena, k, .just(.live));
        }
        const at_end = try c.check_block(env, c.self.body.?) orelse return;
        if (try c.returns_value(c.self)) {
            try c.report(
                try c.print("`{s}` can reach its end without returning a value", .{c.self.name}),
                "end every path with `return`",
            );
        }
        try c.check_success_exit(at_end);
    }

    fn check_block(c: *Checker, start: Env, stmts: []const Stmt) Allocator.Error!?Env {
        var env = start;
        for (stmts, 0..) |s, i| {
            try c.remaining.append(c.arena, stmts[i..]);
            defer _ = c.remaining.pop();
            env = try c.check_stmt(env, s) orelse return null;
        }
        return env;
    }

    fn check_stmt(c: *Checker, before: Env, s: Stmt) Allocator.Error!?Env {
        var env = before;
        switch (s) {
            .read => |x| {
                try c.check_loans(x, false, try c.print("read `{s}`", .{root(x)}));
                if (c.ref_kind(x) == null) try c.require_live(env, x, "reading it");
            },
            .write => |x| try c.check_write(&env, x),
            .share => |sh| {
                // References given whole are reborrowed: `Cursor d = c;` makes `d.list` borrow `c.list`
                c.forget_refs(sh.name);
                const refs = try c.refs_under(sh.source);
                var exclusive = false;
                for (refs) |k| {
                    if (c.ref_kind(k).? == .ref_mut) exclusive = true;
                }
                try c.check_loans(
                    sh.source,
                    exclusive,
                    try c.print(
                        "{s} `{s}`",
                        .{ if (exclusive) "reborrow" else "read", root(sh.source) },
                    ),
                );
                for (refs) |k| {
                    const to = try c.print("{s}{s}", .{ sh.name, k[sh.source.len..] });
                    try c.local_refs.put(c.arena, to, .{ .kind = c.ref_kind(k).?, .target = k });
                }
                if (c.ref_kind(sh.source) == null) {
                    try c.require_live(env, sh.source, "reading it");
                    for (try c.keys(env, sh.source, false)) |k| {
                        const to = try c.print("{s}{s}", .{ sh.name, k[sh.source.len..] });
                        try env.put(c.arena, to, env.get(k).?);
                        // `.{ a, b }` gives both to `x[]`, which then holds them together
                        try c.shares.append(c.arena, .{ .name = to, .source = k });
                    }
                }
            },
            .build => |x| if (try c.effects_of(x)) |effects| if (has_effect(effects, "own")) {
                try env.put(c.arena, x, .just(.live));
            },
            // Replacing a plain field of an owned value writes to it. Otherwise the old owned values under
            // `x` are let go, and the value given next takes their place.
            .reassign => |x| {
                const plain = (try c.keys(env, x, false)).len == 0;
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
                    try c.unshare(k);
                }
            },
            .call => |call| return c.check_call(env, call, null),
            .let_call => |let| return c.check_call(env, let.call, let.name),
            .if_else => |branches| {
                const then_end = try c.check_block(try env.clone(c.arena), branches.then_body);
                const else_end = try c.check_block(try env.clone(c.arena), branches.else_body);
                return c.merge(then_end, else_end);
            },
            .ret => {
                if (try c.returns_value(c.self)) {
                    try c.report(try c.print("`return;` in `{s}`, which returns a value", .{c.self.name}), null);
                }
                try c.check_success_exit(env);
                return null;
            },
            .ret_value => |x| {
                try c.check_return(env, x);
                return null;
            },
            // Gap: a computed reference like `list.head` isn't checked against `from<...>`
            .ret_computed => {
                if (try c.gives(c.self)) {
                    try c.report(
                        try c.print("`{s}` returns an owned value, which can only be returned by name for now", .{c.self.name}),
                        "declare it first, then `return` it",
                    );
                }
                try c.check_success_exit(env);
                return null;
            },
            .ret_error => |name| {
                if (!c.self.can_fail()) {
                    try c.report(
                        try c.print("`return error.{s}` in a function that cannot fail", .{name}),
                        "mark its return with `!`, e.g. `-> !void`",
                    );
                }
                return null;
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
                slot.* = try c.merge(try env.clone(c.arena), slot.*);
                return null;
            },
        }
        return env;
    }

    fn check_capture(c: *Checker, env: *Env, cp: Stmt.Capture) Allocator.Error!void {
        c.forget_refs(cp.name);
        const items = try c.print("{s}[]", .{cp.source});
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
        try c.local_refs.put(c.arena, cp.name, .{ .kind = cp.kind, .target = cp.source });
    }

    fn forget_refs(c: *Checker, x: []const u8) void {
        var i: usize = 0;
        while (i < c.local_refs.count()) {
            if (is_under(c.local_refs.keys()[i], x)) c.local_refs.swapRemoveAt(i) else i += 1;
        }
    }

    fn one_item(c: *Checker, x: []const u8) Allocator.Error!bool {
        const at = std.mem.indexOf(u8, x, "[]") orelse return false;
        try c.report(
            try c.print("can't give away one item of `{s}`, since which items are left couldn't be known", .{x[0..at]}),
            try c.print("take them all with `for ({s}) |item|`", .{x[0..at]}),
        );
        return true;
    }

    fn check_write_then(c: *Checker, before: Env, x: []const u8) Allocator.Error!?Env {
        var env = before;
        try c.check_write(&env, x);
        return env;
    }

    fn check_write(c: *Checker, env: *Env, x: []const u8) Allocator.Error!void {
        try c.check_loans(x, true, try c.print("write `{s}`", .{root(x)}));
        if (c.ref_kind(x) == .ref) {
            const r = c.ref_name(x).?;
            try c.report(
                try c.print("`{s}` is a `&` reference, so it can't be written through", .{r}),
                try c.make_mut_help(r),
            );
        } else if (c.ref_kind(x) == null) {
            try c.require_live(env.*, x, "writing it");
            try c.change(env, x);
        }
    }

    fn check_loop(c: *Checker, entry: Env, l: Stmt.Loop) Allocator.Error!?Env {
        const was_muted = c.muted;
        c.muted = true;
        var top = try entry.clone(c.arena);
        while (true) {
            const next = try c.merge(try top.clone(c.arena), (try c.loop_pass(top, l, entry)).next);
            if (same(next.?, top)) break;
            top = next.?;
        }
        c.muted = was_muted;
        const pass = try c.loop_pass(top, l, entry);
        // The loop ends when the condition is false, or at a `break`
        var exit = try c.merge(
            try c.check_block(try top.clone(c.arena), l.condition),
            pass.broken,
        ) orelse return null;
        // Every item was taken by some pass
        for (l.takes) |source| try c.consume(&exit, try c.print("{s}[]", .{source}), .moved);
        return exit;
    }

    const Pass = struct { next: ?Env, broken: ?Env };

    fn loop_pass(c: *Checker, top: Env, l: Stmt.Loop, entry: Env) Allocator.Error!Pass {
        try c.loops.append(c.arena, .{ .takes = l.takes });
        const after_condition = try c.check_block(try top.clone(c.arena), l.condition);
        const end = if (after_condition) |env| try c.check_block(
            env,
            l.body,
        ) else null;
        const exits = c.loops.pop().?;
        return .{
            .next = try c.leave_body(try c.merge(end, exits.continues), entry),
            .broken = try c.leave_body(exits.breaks, entry),
        };
    }

    fn leave_body(c: *Checker, env: ?Env, entry: Env) Allocator.Error!?Env {
        const left = env orelse return null;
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
                try reported.appendSlice(c.arena, try c.group(x));
                try c.report(
                    try c.print("`{s}` is created in the loop but may still be Live at the end of a pass, so it leaks", .{x}),
                    try c.print("free `{s}` before the end of the loop body", .{x}),
                );
            }
        }
        return kept;
    }

    fn check_call(c: *Checker, before: Env, call: Call, declares: ?[]const u8) Allocator.Error!?Env {
        if (declares) |x| c.forget_refs(x);
        var env = try before.clone(c.arena);
        const callee = try c.apply_call(&env, call);
        const owned = try c.gives(callee);
        if (declares == null and owned) {
            try c.report(
                try c.print("`{s}` returns an owned value, but it's dropped here, so it leaks", .{call.func}),
                "keep it, e.g. `Bar x = ...;`, and free it when you're done",
            );
        }
        if (declares) |x| {
            if (callee) |f| for (try c.leaves(f.returns, x)) |k| try env.put(c.arena, k, .just(.live));
            if (callee) |f| if (from_index(f)) |i| if (i < call.args.len) {
                for (try c.ref_fields(f.returns, x)) |r| {
                    try c.local_refs.put(
                        c.arena,
                        r.path,
                        .{
                            .kind = r.kind,
                            .target = call.args[i].name(),
                        },
                    );
                }
            };
        }
        switch (call.on_error) {
            // On error this function exits and is rolled back too so nothing to check
            .cannot_fail, .propagate => return env,
            .handle => |handler| {
                const after_handler = try c.check_block(before, handler);
                if (declares) |x| if (after_handler != null) {
                    try c.report(
                        try c.print("the `catch` block for `{s}` must leave the function", .{x}),
                        "a block gives no value; end it with `return`, or use `catch <value>`",
                    );
                    return env;
                };
                return c.merge(env, after_handler);
            },
            .replace => |replacement| {
                const r = replacement orelse {
                    if (declares) |x| try c.check_same_ownership(x, call, owned, false);
                    return c.merge(env, before);
                };
                if (declares) |x| try c.check_same_ownership(x, call, owned, try c.gives(c.find_fn(r.func)));
                return c.merge(env, try c.check_call(before, r.*, declares));
            },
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
            if (held != null and owned) {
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
                    if (callee.builtin != null) {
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
                    if (a == .ref_mut) try c.change(env, x);
                },
            }
            // A value that isn't owned is copied into the call, which only reads it
            const exclusive = c.passed_kind(a) == .ref_mut or (c.passed_kind(a) == .value and owned);
            try c.check_loans(x, exclusive, try c.print("pass `{f}` to `{s}`", .{ a, callee.name }));
        }
        return callee;
    }

    fn check_aliasing(c: *Checker, env: Env, callee: *const FnDecl, args: []const Arg) Allocator.Error!void {
        for (args, 0..) |a, i| {
            if ((try c.keys(env, a.name(), true)).len == 0 and c.ref_kind(a.name()) == null) continue;
            for (args[i + 1 ..]) |b| {
                if (!overlaps(a.name(), b.name())) continue;
                if (c.passed_kind(a) == .ref and c.passed_kind(b) == .ref) continue;
                try c.report(
                    try c.print("`{s}` is passed to `{s}` twice, as `{f}` and `{f}`", .{ a.name(), callee.name, a, b }),
                    try c.print("a `&mut` borrow or an owned value given whole must be the only use of `{s}` in a call", .{a.name()}),
                );
            }
        }
    }

    fn check_borrow(c: *Checker, env: *Env, b: Stmt.Borrow) Allocator.Error!void {
        c.forget_refs(b.ref);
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
        try c.local_refs.put(c.arena, b.ref, .{ .kind = kind, .target = b.target });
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

    fn check_through(c: *Checker, path: []const u8, op: []const u8) Allocator.Error!void {
        var nodes: std.ArrayList([]const u8) = .empty;
        var via: std.ArrayList([]const u8) = .empty;
        try nodes.append(c.arena, path);
        var i: usize = 0;
        while (i < nodes.items.len) : (i += 1) {
            var it = c.local_refs.iterator();
            while (it.next()) |e| {
                const k = e.key_ptr.*;
                if (e.value_ptr.kind != .ref_mut or !overlaps(k, nodes.items[i]) or contains(via.items, k)) continue;
                try via.append(c.arena, k);
                try nodes.append(c.arena, e.value_ptr.target);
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

    fn borrows_from(c: *Checker, r: []const u8, x: []const u8) bool {
        return c.reaches(c.local_refs.get(r).?.target, x, c.local_refs.count());
    }

    fn reaches(c: *Checker, target: []const u8, x: []const u8, depth: usize) bool {
        if (is_under(target, x)) return true;
        if (depth == 0) return false;
        var it = c.local_refs.iterator();
        while (it.next()) |e| {
            if (overlaps(e.key_ptr.*, target) and c.reaches(e.value_ptr.target, x, depth - 1)) return true;
        }
        return false;
    }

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

    // Everything that shares `x`'s value, `x` included: `c = b; d = b;` makes `b`, `c` and `d` one group
    fn group(c: *Checker, x: []const u8) Allocator.Error![]const []const u8 {
        var members: std.ArrayList([]const u8) = .empty;
        try members.append(c.arena, x);
        var i: usize = 0;
        while (i < members.items.len) : (i += 1) {
            const m = members.items[i];
            for (c.shares.items) |link| {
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
        for ((try c.group(x))[1..]) |other| {
            if (scope) |s| if (!s.contains(other)) continue;
            if (env.get(other)) |s| if (s.set.contains(.live)) return true;
        }
        return false;
    }

    fn group_state(c: *Checker, env: Env, x: []const u8) Allocator.Error!StateSet {
        var out: StateSet = .{ .set = .empty };
        for (try c.group(x)) |m| {
            if (env.get(m)) |s| out = out.merge(s);
        }
        out.set.remove(.changed);
        return if (out.set.count() == 0) env.get(x).? else out;
    }

    fn change(c: *Checker, env: *Env, x: []const u8) Allocator.Error!void {
        for (try c.keys(env.*, x, true)) |k| {
            for ((try c.group(k))[1..]) |m| {
                if (env.contains(m)) try env.put(c.arena, m, .just(.changed));
            }
        }
    }

    fn consume(c: *Checker, env: *Env, x: []const u8, h: states.State) Allocator.Error!void {
        for (try c.keys(env.*, x, false)) |k| {
            for (try c.group(k)) |m| {
                if (env.contains(m)) try env.put(c.arena, m, .just(h));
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

    fn leaves(c: *Checker, effects: []const Effect, x: []const u8) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        try c.collect_leaves(&out, effects, x, &.{});
        return out.items;
    }

    // `inside` is the structs already being looked into, so a struct that owns another of itself ends
    fn collect_leaves(c: *Checker, out: *std.ArrayList([]const u8), effects: []const Effect, x: []const u8, inside: []const []const u8) Allocator.Error!void {
        if (has_effect(effects, "ref") or has_effect(effects, "refmut")) return;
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

    // In a method of `T`, a `frees` parameter of type `~T` is freed once everything it owns has been.
    // `own<*T>` doesn't count: its memory still has to go back to its allocator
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

    fn element_effects(c: *Checker, effects: []const Effect) Allocator.Error!?[]const Effect {
        for (effects) |e| {
            const name = if (e.args.len == 1) e.args[0] else e.name;
            if (!std.mem.startsWith(u8, name, "[")) continue;
            const item = name[(std.mem.indexOfScalar(u8, name, ']') orelse continue) + 1 ..];
            const effect: Effect = if (std.mem.startsWith(u8, item, "~"))
                .{ .name = "own", .args = try c.arena.dupe([]const u8, &.{item[1..]}) }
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

    fn gives(c: *Checker, f: ?*const FnDecl) Allocator.Error!bool {
        const callee = f orelse return false;
        return (try c.leaves(callee.returns, "result")).len > 0;
    }

    fn returns_value(c: *Checker, f: *const FnDecl) Allocator.Error!bool {
        return try c.gives(f) or return_kind(f) != null;
    }

    // Gap: this is for every path, so `if (k) { c = make(); }` also unshares `c` where `k` is false
    fn unshare(c: *Checker, x: []const u8) Allocator.Error!void {
        var i: usize = 0;
        while (i < c.shares.items.len) {
            const link = c.shares.items[i];
            if (std.mem.eql(u8, link.name, x) or std.mem.eql(u8, link.source, x)) _ = c.shares.swapRemove(i) else i += 1;
        }
    }

    fn make_mut_help(c: *Checker, x: []const u8) Allocator.Error![]const u8 {
        return c.print("make `{s}` a `&mut` {s}", .{ x, if (is_param(c.self, x)) "parameter" else "borrow" });
    }

    fn ref_kind(c: *Checker, path: []const u8) ?Arg.Kind {
        const r = c.ref_name(path) orelse return null;
        if (c.local_refs.get(r)) |l| return l.kind;
        for (c.self.params) |p| {
            if (std.mem.eql(u8, p.name, r)) return param_kind(p);
        }
        return null;
    }

    fn ref_name(c: *Checker, path: []const u8) ?[]const u8 {
        const x = root(path);
        for (c.self.params) |p| {
            if (std.mem.eql(u8, p.name, x)) return if (param_kind(p) == .value) null else x;
        }
        var end = x.len;
        while (true) {
            if (c.local_refs.contains(path[0..end])) return path[0..end];
            if (end == path.len) return null;
            end = std.mem.indexOfScalarPos(u8, path, end + 1, '.') orelse path.len;
        }
    }

    fn refs_under(c: *Checker, x: []const u8) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (c.ref_name(x)) |r| if (std.mem.eql(u8, r, x)) try out.append(c.arena, x);
        for (c.local_refs.keys()) |k| {
            if (!std.mem.eql(u8, k, x) and is_under(k, x)) try out.append(c.arena, k);
        }
        return out.items;
    }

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
            .value => |x| c.ref_kind(x) orelse .value,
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
                    try c.print("use `try {s}(...)` or add a `catch`", .{callee.name}),
                );
            },
            .propagate, .handle, .replace => if (!callee.can_fail()) {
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
        for (try c.keys(env, x, true)) |k| {
            const s = env.get(k).?;
            if (s.is_exactly(.live)) continue;
            try c.report(
                try c.print("{s} needs `{s}` to be Live, but it may be {f}", .{ action, k, s }),
                if (s.set.contains(.changed)) try c.print(
                    "a value sharing `{s}` was written to, and after that only it can be used",
                    .{k},
                ) else null,
            );
        }
    }

    fn check_destroy(c: *Checker, env: Env, x: []const u8) Allocator.Error!void {
        for (try c.keys(env, x, true)) |k| {
            const s = env.get(k).?;
            if (std.mem.eql(u8, k, x) or !is_under(k, x)) {
                if (!s.is_exactly(.live)) try c.report(
                    try c.print("destroying it needs `{s}` to be Live, but it may be {f}", .{ k, s }),
                    null,
                );
            } else if (s.set.contains(.live)) {
                try c.report(
                    try c.print("destroying `{s}` frees only its memory, so `{s}` may leak", .{ x, k }),
                    try c.print("free `{s}` before destroying `{s}`", .{ k, x }),
                );
            }
        }
    }

    fn merge(c: *Checker, a: ?Env, b: ?Env) Allocator.Error!?Env {
        var out = a orelse return b;
        const other = b orelse return a;
        var it = other.iterator();
        while (it.next()) |entry| {
            const x = entry.key_ptr.*;
            const s = entry.value_ptr.*;
            try out.put(c.arena, x, if (out.get(x)) |mine| mine.merge(s) else s);
        }
        return out;
    }

    fn check_success_exit(c: *Checker, env: Env) Allocator.Error!void {
        const same_on_every_path = "it must end in the same state on every path";
        for (c.self.params) |p| {
            var owned = try c.leaves(p.effects, p.name);
            if (c.frees_itself(p)) owned = try without(c.arena, owned, p.name);
            if (owned.len == 0) continue;
            var s: StateSet = .{ .set = .empty };
            for (owned) |k| s = s.merge(try c.group_state(env, k));
            const fit = fitting_effect(s);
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
        var done: std.ArrayList([]const u8) = .empty;
        var it = env.iterator();
        while (it.next()) |entry| {
            const x = entry.key_ptr.*;
            if (contains(done.items, x)) continue;
            const members = try c.group(x);
            try done.appendSlice(c.arena, members);
            if (any_param(c.self, members)) continue;
            if ((try c.group_state(env, x)).set.contains(.live)) {
                try c.report(
                    try c.print("`{s}` may still be Live at exit, so it leaks", .{x}),
                    try c.print("free `{s}` on every path", .{x}),
                );
            }
        }
    }
};

fn mentions(s: Stmt, x: []const u8) bool {
    return switch (s) {
        .read, .write, .reassign, .build, .ret_value => |y| overlaps(x, y),
        .capture => |cp| overlaps(x, cp.source),
        .share => |sh| overlaps(x, sh.name) or overlaps(x, sh.source),
        .borrow => |b| overlaps(x, b.target),
        .call => |call| call_mentions(call, x),
        .let_call => |let| call_mentions(let.call, x),
        .if_else => |b| block_mentions(b.then_body, x) or block_mentions(b.else_body, x),
        .loop => |l| block_mentions(l.condition, x) or block_mentions(l.body, x),
        .ret, .ret_computed, .ret_error, .loop_break, .loop_continue => false,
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
            .capture => |cp| if (std.mem.eql(u8, cp.name, x)) return true,
            .if_else => |b| if (block_declares(b.then_body, x) or block_declares(b.else_body, x)) return true,
            .loop => |l| if (block_declares(l.body, x)) return true,
            else => {},
        }
    }
    return false;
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

fn is_param(f: *const FnDecl, x: []const u8) bool {
    for (f.params) |p| {
        if (std.mem.eql(u8, p.name, x)) return true;
    }
    return false;
}

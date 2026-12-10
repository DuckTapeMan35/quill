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
const HeapSet = states.HeapSet;

pub const Diagnostic = struct {
    where: []const u8,
    message: []const u8,
    help: ?[]const u8 = null,

    pub fn format(d: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("error: {s}\n  --> in {s}", .{ d.message, d.where });
        if (d.help) |help| try w.print("\n  = help: {s}", .{help});
    }
};

const Env = std.array_hash_map.String(HeapSet);

const LocalRef = struct { kind: Arg.Kind, target: []const u8 };

const LoopExits = struct { breaks: ?Env = null, continues: ?Env = null };

fn find_effect(effects: []const Effect, name: []const u8) ?Effect {
    for (effects) |e| {
        if (std.mem.eql(u8, e.name, name)) return e;
    }
    return null;
}

fn has_effect(effects: []const Effect, name: []const u8) bool {
    return find_effect(effects, name) != null;
}

fn is_owned(p: Param) bool {
    return has_effect(p.effects, "own");
}

fn ownership(p: Param) ?[]const u8 {
    if (has_effect(p.effects, "frees")) return "frees";
    if (has_effect(p.effects, "keeps")) return "keeps";
    return null;
}

fn param_kind(p: Param) Arg.Kind {
    if (has_effect(p.effects, "ref")) return .ref;
    if (has_effect(p.effects, "refmut")) return .ref_mut;
    return .value;
}

fn why_passed(p: Param) []const u8 {
    if (has_effect(p.effects, "ref")) return "only reads it";
    if (has_effect(p.effects, "refmut")) return "may change it";
    if (is_owned(p)) return "takes ownership of it";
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

fn returns_value(f: *const FnDecl) bool {
    return returns_owned(f) or return_kind(f) != null;
}

fn ref_text(kind: Arg.Kind) []const u8 {
    return if (kind == .ref_mut) "&mut" else "&";
}

fn returns_owned(f: ?*const FnDecl) bool {
    return if (f) |callee| has_effect(callee.returns, "own") else false;
}

fn fitting_effect(s: HeapSet) ?[]const u8 {
    if (s.is_exactly(.live)) return "keeps";
    if (!s.set.contains(.live)) return "frees";
    return null;
}

pub fn check_program(arena: Allocator, structs: []const StructDecl, fns: []const FnDecl) Allocator.Error![]Diagnostic {
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    try types.check(arena, structs, fns, &diagnostics);
    for (fns) |*f| {
        var c: Checker = .{
            .arena = arena,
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

const Checker = struct {
    arena: Allocator,
    fns: []const FnDecl,
    self: *const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
    local_refs: std.array_hash_map.String(LocalRef) = .empty,
    shares: std.array_hash_map.String([]const u8) = .empty,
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
        } else if (env.contains(x) or returns_owned(f)) {
            if (!returns_owned(f)) {
                try c.report(
                    try c.print("`return {s}` gives away `{s}`, but `{s}` doesn't return an owned value", .{ x, x, f.name }),
                    "declare an owned return, e.g. `-> own<Bar>`",
                );
            }
            try c.require_live(env, x, "returning it");
            if (env.contains(x)) try c.consume(&env, x, .moved);
        }
        try c.check_success_exit(env);
    }

    fn check_signature(c: *Checker) Allocator.Error!void {
        const f = c.self;
        const kind = return_kind(f) orelse return;
        const help = "name the reference parameter it borrows from, e.g. `-> &Item from<list>`";
        const from = find_effect(f.returns, "from") orelse {
            return c.report(try c.print("`{s}` returns a reference but doesn't say what it borrows from", .{f.name}), help);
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
            if (is_owned(p)) try env.put(c.arena, p.name, .just(.live));
        }
        const at_end = try c.check_block(env, c.self.body.?) orelse return;
        if (returns_value(c.self)) {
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
            // Untracked names, like an i64 local, have nothing to check
            .read => |x| {
                try c.check_loans(x, false, try c.print("read `{s}`", .{x}));
                if (c.ref_kind(x) == null and env.contains(x)) try c.require_live(env, x, "reading it");
            },
            .write => |x| {
                try c.check_loans(x, true, try c.print("write `{s}`", .{x}));
                if (c.ref_kind(x) == .ref) {
                    try c.report(
                        try c.print("`{s}` is a `&` reference, so it can't be written through", .{x}),
                        try c.make_mut_help(x),
                    );
                } else if (c.ref_kind(x) == null and env.contains(x)) {
                    try c.require_live(env, x, "writing it");
                    try c.change(&env, x);
                }
            },
            // Sharing is a read; values without an obligation, like a `Point`, are just copied
            .share => |sh| {
                try c.check_loans(sh.source, false, try c.print("read `{s}`", .{sh.source}));
                if (c.ref_kind(sh.source) == null) if (env.get(sh.source)) |state| {
                    try c.require_live(env, sh.source, try c.print("sharing it with `{s}`", .{sh.name}));
                    try env.put(c.arena, sh.name, state);
                    try c.shares.put(c.arena, sh.name, sh.source);
                };
            },
            .reassign => |x| {
                try c.check_loans(x, true, try c.print("replace `{s}`", .{x}));
                if (c.ref_kind(x) == .ref) {
                    try c.report(
                        try c.print("`{s}` is a `&` reference, so it can't be written through", .{x}),
                        try c.make_mut_help(x),
                    );
                } else if (env.get(x)) |old| {
                    // Unless a sharer still holds the old value, nothing could consume it
                    if (old.set.contains(.live) and !try c.other_holder(env, x, null)) {
                        try c.report(
                            try c.print("`{s}` is replaced while it may still be Live, so its old value leaks", .{x}),
                            try c.print("free `{s}` before giving it a new value", .{x}),
                        );
                    }
                    try c.unshare(x);
                    try env.put(c.arena, x, .just(.live));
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
                if (returns_value(c.self)) {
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
                if (returns_owned(c.self)) {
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
            .loop => |l| return c.check_loop(env, l),
            .loop_break, .loop_continue => {
                const exits = &c.loops.items[c.loops.items.len - 1];
                const slot = if (s == .loop_break) &exits.breaks else &exits.continues;
                slot.* = try c.merge(try env.clone(c.arena), slot.*);
                return null;
            },
        }
        return env;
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
        return c.merge(try c.check_block(try top.clone(c.arena), l.condition), pass.broken);
    }

    const Pass = struct { next: ?Env, broken: ?Env };

    fn loop_pass(c: *Checker, top: Env, l: Stmt.Loop, entry: Env) Allocator.Error!Pass {
        try c.loops.append(c.arena, .{});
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
        var env = try before.clone(c.arena);
        const callee = try c.apply_call(&env, call);
        const owned = returns_owned(callee);
        if (declares == null and owned) {
            try c.report(
                try c.print("`{s}` returns an owned value, but it's dropped here, so it leaks", .{call.func}),
                "keep it, e.g. `Bar x = ...;`, and free it when you're done",
            );
        }
        if (declares) |x| {
            if (owned) try env.put(c.arena, x, .just(.live));
            if (callee) |f| if (return_kind(f)) |kind| if (from_index(f)) |i| if (i < call.args.len) {
                try c.local_refs.put(c.arena, x, .{ .kind = kind, .target = call.args[i].name() });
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
                if (declares) |x| try c.check_same_ownership(x, call, owned, returns_owned(c.find_fn(r.func)));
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
            if (held != null and is_owned(p)) {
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
                    try c.print("`{s}` {s}; pass `{f}`", .{ callee.name, why_passed(p), expected }),
                );
                continue;
            }
            switch (a) {
                .value => if (is_owned(p)) {
                    try c.require_live(env.*, x, try c.print("passing it to `{s}`", .{callee.name}));
                    if (std.mem.eql(u8, ownership(p) orelse "", "frees")) try c.consume(env, x, .freed) else try c.change(env, x);
                },
                // Untracked values, like an i64, have nothing to check
                .ref, .ref_mut => if (held == null and env.contains(x)) {
                    try c.require_live(env.*, x, try c.print("borrowing it for `{s}`", .{callee.name}));
                    if (a == .ref_mut) try c.change(env, x);
                },
            }
            // A value that isn't owned is copied into the call, which only reads it
            const exclusive = c.passed_kind(a) == .ref_mut or (c.passed_kind(a) == .value and is_owned(p));
            try c.check_loans(x, exclusive, try c.print("pass `{f}` to `{s}`", .{ a, callee.name }));
        }
        return callee;
    }

    fn check_aliasing(c: *Checker, env: Env, callee: *const FnDecl, args: []const Arg) Allocator.Error!void {
        for (args, 0..) |a, i| {
            if (!env.contains(a.name()) and c.ref_kind(a.name()) == null) continue;
            for (args[i + 1 ..]) |b| {
                if (!std.mem.eql(u8, a.name(), b.name())) continue;
                if (c.passed_kind(a) == .ref and c.passed_kind(b) == .ref) continue;
                try c.report(
                    try c.print("`{s}` is passed to `{s}` twice, as `{f}` and `{f}`", .{ a.name(), callee.name, a, b }),
                    try c.print("a `&mut` borrow or an owned value given whole must be the only use of `{s}` in a call", .{a.name()}),
                );
            }
        }
    }

    fn check_borrow(c: *Checker, env: *Env, b: Stmt.Borrow) Allocator.Error!void {
        const kind: Arg.Kind = if (b.exclusive) .ref_mut else .ref;
        if (c.ref_kind(b.target)) |held| {
            if (held == .ref and kind == .ref_mut) {
                try c.report(
                    try c.print("can't take `&mut {s}` from a `&` reference", .{b.target}),
                    try c.make_mut_help(b.target),
                );
            }
        } else if (env.contains(b.target)) {
            try c.require_live(env.*, b.target, try c.print("borrowing it as `{s}`", .{b.ref}));
            if (b.exclusive) try c.change(env, b.target);
        }
        try c.check_loans(b.target, b.exclusive, try c.print("take `{f}`", .{Arg.of(kind, b.target)}));
        try c.local_refs.put(c.arena, b.ref, .{ .kind = kind, .target = b.target });
    }

    fn check_loans(c: *Checker, x: []const u8, exclusive: bool, op: []const u8) Allocator.Error!void {
        var it = c.local_refs.iterator();
        while (it.next()) |entry| {
            const r = entry.key_ptr.*;
            const kind = entry.value_ptr.kind;
            if (!exclusive and kind == .ref) continue;
            if (!c.borrows_from(r, x) or !c.used_from_here(r)) continue;
            try c.report(
                try c.print("can't {s} while `{s}` borrows it{s}", .{ op, r, if (kind == .ref_mut) " with `&mut`" else "" }),
                try c.print("`{s}` is used later; this is allowed after its last use", .{r}),
            );
        }
    }

    fn borrows_from(c: *Checker, r: []const u8, x: []const u8) bool {
        var target = c.local_refs.get(r).?.target;
        while (true) {
            if (std.mem.eql(u8, target, x)) return true;
            target = (c.local_refs.get(target) orelse return false).target;
        }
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
            var it = c.shares.iterator();
            while (it.next()) |e| {
                const other = if (std.mem.eql(u8, e.key_ptr.*, m))
                    e.value_ptr.*
                else if (std.mem.eql(u8, e.value_ptr.*, m))
                    e.key_ptr.*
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

    fn group_state(c: *Checker, env: Env, x: []const u8) Allocator.Error!HeapSet {
        var out: HeapSet = .{ .set = .empty };
        for (try c.group(x)) |m| {
            if (env.get(m)) |s| out = out.merge(s);
        }
        out.set.remove(.changed);
        return if (out.set.count() == 0) env.get(x).? else out;
    }

    fn change(c: *Checker, env: *Env, x: []const u8) Allocator.Error!void {
        for ((try c.group(x))[1..]) |m| {
            if (env.contains(m)) try env.put(c.arena, m, .just(.changed));
        }
    }

    fn consume(c: *Checker, env: *Env, x: []const u8, h: states.Heap) Allocator.Error!void {
        for (try c.group(x)) |m| {
            if (env.contains(m)) try env.put(c.arena, m, .just(h));
        }
    }

    // Gap: this is for every path, so `if (k) { c = make(); }` also unshares `c` where `k` is false
    fn unshare(c: *Checker, x: []const u8) Allocator.Error!void {
        _ = c.shares.swapRemove(x);
        var i: usize = 0;
        while (i < c.shares.count()) {
            if (std.mem.eql(u8, c.shares.values()[i], x)) c.shares.swapRemoveAt(i) else i += 1;
        }
    }

    fn make_mut_help(c: *Checker, x: []const u8) Allocator.Error![]const u8 {
        return c.print("make `{s}` a `&mut` {s}", .{ x, if (is_param(c.self, x)) "parameter" else "borrow" });
    }

    fn ref_kind(c: *Checker, x: []const u8) ?Arg.Kind {
        if (c.local_refs.get(x)) |r| return r.kind;
        for (c.self.params) |p| {
            if (!std.mem.eql(u8, p.name, x)) continue;
            const kind = param_kind(p);
            return if (kind == .value) null else kind;
        }
        return null;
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
        const s = env.get(x) orelse {
            return c.report(try c.print("`{s}` is not an owned value in scope", .{x}), null);
        };
        if (!s.is_exactly(.live)) {
            try c.report(
                try c.print("{s} needs `{s}` to be Live, but it may be {f}", .{ action, x, s }),
                if (s.set.contains(.changed)) try c.print("a value sharing `{s}` was written to, and after that only it can be used", .{x}) else null,
            );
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
            if (!is_owned(p)) continue;
            const s = try c.group_state(env, p.name);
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
        .read, .write, .reassign, .ret_value => |y| std.mem.eql(u8, x, y),
        .share => |sh| std.mem.eql(u8, x, sh.name) or std.mem.eql(u8, x, sh.source),
        .borrow => |b| std.mem.eql(u8, x, b.target),
        .call => |call| call_mentions(call, x),
        .let_call => |let| call_mentions(let.call, x),
        .if_else => |b| block_mentions(b.then_body, x) or block_mentions(b.else_body, x),
        .loop => |l| block_mentions(l.condition, x) or block_mentions(l.body, x),
        .ret, .ret_computed, .ret_error, .loop_break, .loop_continue => false,
    };
}

fn call_mentions(call: Call, x: []const u8) bool {
    for (call.args) |a| {
        if (std.mem.eql(u8, x, a.name())) return true;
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

fn any_param(f: *const FnDecl, names: []const []const u8) bool {
    for (names) |x| {
        if (is_param(f, x)) return true;
    }
    return false;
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

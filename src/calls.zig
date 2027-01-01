const std = @import("std");
const syntax = @import("syntax.zig");
const effects = @import("effects.zig");
const Diagnostic = @import("checker.zig").Diagnostic;

const Allocator = std.mem.Allocator;
const Effect = syntax.Effect;
const Expr = syntax.Expr;
const FnDecl = syntax.FnDecl;
const Stmt = syntax.Stmt;
const StructDecl = syntax.StructDecl;

pub fn check(arena: Allocator, structs: []const StructDecl, fns: []const FnDecl, diagnostics: *std.ArrayList(Diagnostic)) Allocator.Error!void {
    var s: System = .{ .arena = arena, .fns = fns, .diagnostics = diagnostics };
    try s.link_externs();
    var first: std.StringHashMapUnmanaged(*const FnDecl) = .empty;
    for (fns) |*f| if (f.defines()) |name| {
        s.where = try s.print("fn {s}", .{f.name});
        const earlier = try first.getOrPut(arena, name);
        if (!earlier.found_existing) {
            earlier.value_ptr.* = f;
        } else if (kind_of(earlier.value_ptr.*.*) != kind_of(f.*)) try s.report(
            try s.print(
                "`{s}` defines `{s}` {s}, but `{s}` defines it {s}",
                .{ f.name, name, kind_of(f.*).text(), earlier.value_ptr.*.name, kind_of(earlier.value_ptr.*.*).text() },
            ),
            "an effect is on values, done by calls, or promised by them, and only one of those",
        );
        if (f.spreads()) {
            const d = try s.spreading.getOrPut(arena, name);
            if (!d.found_existing) d.value_ptr.* = .empty;
            if (try s.read_definition(f)) |definition| try d.value_ptr.append(arena, definition);
        } else if (f.promises()) {
            const d = try s.promised.getOrPut(arena, name);
            if (!d.found_existing) d.value_ptr.* = .empty;
            try s.read_promise(f, d.value_ptr.items);
            try d.value_ptr.append(arena, f);
        }
    };
    for (structs) |st| {
        s.where = try s.print("struct {s}", .{st.name});
        for (st.fields) |field| try s.only_on_calls(field.effects);
    }
    for (fns) |f| if (f.builtin) |b| if (b == .allocator) {
        for ([_][]const u8{ "alloc", "resize", "free" }) |method| try s.allocating.put(
            arena,
            try s.print("{s}.{s}", .{ b.allocator, method }),
            {},
        );
    };
    for (fns) |*f| {
        s.where = try s.print("fn {s}", .{f.name});
        s.self = f;
        for (f.params) |p| try s.only_on_calls(p.effects);
        for (f.locals) |local| try s.only_on_calls(local.effects);
        try s.only_on_calls(f.returns);
        if (f.compile_time()) continue;
        const body = f.body orelse continue;
        // What an allocator does for the runtime is its own bookkeeping, and its signature is fixed
        if (!s.allocating.contains(f.name)) for (s.spreading.keys(), s.spreading.values()) |name, definitions| {
            if (!f.has_call_effect(name)) try s.check_undeclared(f, name, definitions.items, body);
        };
        for (f.effects) |e| if (s.promised.get(e.name)) |definitions| try s.check_promise(
            f,
            e,
            definitions.items,
            body,
        );
    }
}

// No file of a program can be named `std`, so only the standard library's names start with `std.`
fn in_std(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "std.");
}

// A copy made for type arguments calls what they bring, so what it can do depends on them. As Zig works
// out error sets, its `io` and the effects calls can do are worked out from its body, until nothing more
// is found, and its callers are held to them. The standard library can't say an effect a program
// defines, so what its functions do of one is worked out the same way.
pub fn work_out(arena: Allocator, structs: []const StructDecl, written: []const FnDecl) Allocator.Error![]const FnDecl {
    const fns = try arena.dupe(FnDecl, written);
    // What's wrong with a definition is reported once, by `check`
    var unread: std.ArrayList(Diagnostic) = .empty;
    var s: System = .{ .arena = arena, .fns = fns, .diagnostics = &unread };
    try s.link_externs();
    for (fns) |*f| if (f.spreads()) {
        const d = try s.spreading.getOrPut(arena, f.defines().?);
        if (!d.found_existing) d.value_ptr.* = .empty;
        if (try s.read_definition(f)) |definition| try d.value_ptr.append(arena, definition);
    };
    var changed = true;
    while (changed) {
        changed = false;
        for (fns) |*f| {
            if (f.compile_time()) continue;
            const body = f.body orelse continue;
            var found: std.ArrayList(Effect) = .empty;
            if (f.made and !f.does_io() and (s.callee_with(
                body,
                "io",
            ) orelse s.callee_with(
                body,
                "irrevocable",
            )) != null) try found.append(
                arena,
                .{ .name = "io" },
            );
            if (f.made and !f.suspends() and s.callee_with(body, "suspends") != null) try found.append(
                arena,
                .{ .name = "suspends" },
            );
            for (s.spreading.keys(), s.spreading.values()) |name, definitions| {
                if (!f.made and !(in_std(f.name) and !in_std(name))) continue;
                if (f.has_call_effect(name)) continue;
                if (s.callee_with(body, name) == null and try s.done_by(body, definitions.items) == null) continue;
                try found.append(arena, .{ .name = name });
            }
            if (found.items.len == 0) continue;
            f.effects = try std.mem.concat(arena, Effect, &.{ f.effects, found.items });
            changed = true;
        }
    }
    for (fns) |*f| {
        f.futures = try holds_future(arena, structs, f.returns, &.{});
        for (f.params) |p| f.futures = f.futures or try holds_future(arena, structs, p.effects, &.{});
    }
    try s.mark_callees(fns);
    return fns;
}

const future_type = "std.io.Future(";

fn holds_future(arena: Allocator, structs: []const StructDecl, given: []const Effect, inside: []const []const u8) Allocator.Error!bool {
    for (given) |e| {
        const written = if (e.args.len == 1) e.args[0] else e.name;
        if (std.mem.find(u8, written, future_type) != null) return true;
        const items = if (std.mem.findScalarLast(u8, written, ']')) |i| written[i + 1 ..] else written;
        const name = std.mem.trimStart(u8, items, "*~&");
        for (inside) |x| {
            if (std.mem.eql(u8, x, name)) break;
        } else for (structs) |st| {
            if (!std.mem.eql(u8, st.name, name)) continue;
            const deeper = try std.mem.concat(arena, []const u8, &.{ inside, &.{name} });
            for (st.fields) |field| if (try holds_future(arena, structs, field.effects, deeper)) return true;
        }
    }
    return false;
}

const Kind = enum {
    values,
    spreads,
    promises,

    fn text(k: Kind) []const u8 {
        return switch (k) {
            .values => "on values",
            .spreads => "as an effect calls can do",
            .promises => "as an effect calls promise",
        };
    }
};

fn kind_of(f: FnDecl) Kind {
    if (f.spreads()) return .spreads;
    if (f.promises()) return .promises;
    return .values;
}

// One way to keep a promise: what's done, in order, worked out for the values it's given
const Way = struct { definition: *const FnDecl, ops: []const Expr };

// Where one path stands with a promise: kept, or how far through each way of keeping it
const Keeping = struct {
    kept: bool,
    steps: []const u16 = &.{},

    fn eql(a: Keeping, b: Keeping) bool {
        return a.kept == b.kept and std.mem.eql(u16, a.steps, b.steps);
    }
};

const KeepingExits = struct { breaks: std.ArrayList(Keeping) = .empty, continues: std.ArrayList(Keeping) = .empty };

// An extern's name, as `std.io.write`, to the C function it names
const Links = std.StringHashMapUnmanaged([]const u8);
const no_links: Links = .empty;

// A spreading effect's definition: its operations, with its parameters standing for anything
const Definition = struct { function: *const FnDecl, ops: []const Expr, any: []const []const u8 };

// Where a path can be through a definition's operations: how many it has done, and what each
// parameter has stood for in them
const Progress = struct {
    step: usize,
    bound: []const ?Expr,

    fn eql(a: Progress, b: Progress) bool {
        if (a.step != b.step) return false;
        for (a.bound, b.bound) |x, y| {
            if ((x == null) != (y == null)) return false;
            if (x) |e| if (!matches(&no_links, e, y.?, &.{}, &.{})) return false;
        }
        return true;
    }
};

const Paths = []const Progress;

const LoopExits = struct { breaks: std.ArrayList(Progress) = .empty, continues: std.ArrayList(Progress) = .empty };

const System = struct {
    arena: Allocator,
    fns: []const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
    spreading: std.StringArrayHashMapUnmanaged(std.ArrayList(Definition)) = .empty,
    allocating: std.StringHashMapUnmanaged(void) = .empty, // "Bump.alloc": what the runtime calls
    promised: std.StringArrayHashMapUnmanaged(std.ArrayList(*const FnDecl)) = .empty,
    where: []const u8 = "",
    place: ?syntax.Place = null,
    // While one body is walked for one definition
    definition: Definition = undefined,
    completed: bool = false,
    completed_at: ?syntax.Place = null,
    loops: std.ArrayList(LoopExits) = .empty,
    self: *const FnDecl = undefined,
    // While one body is walked for one promise
    promise: Effect = undefined,
    ways: []const Way = &.{},
    keeping_loops: std.ArrayList(KeepingExits) = .empty,
    links: Links = .empty,

    fn print(s: *System, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(s.arena, fmt, args);
    }

    fn report(s: *System, message: []const u8, help: ?[]const u8) Allocator.Error!void {
        for (s.diagnostics.items) |d| {
            if (std.mem.eql(u8, d.where, s.where) and std.mem.eql(u8, d.message, message)) return;
        }
        try s.diagnostics.append(s.arena, .{
            .where = s.where,
            .place = s.place,
            .message = message,
            .help = help,
        });
    }

    fn link_externs(s: *System) Allocator.Error!void {
        for (s.fns) |f| if (f.body == null) if (f.link_name) |c| try s.links.put(s.arena, f.name, c);
    }

    fn only_on_calls(s: *System, list: []const Effect) Allocator.Error!void {
        for (list) |e| {
            const how = if (s.spreading.contains(e.name)) "can do" else if (s.promised.contains(e.name)) "promise" else continue;
            try s.report(
                try s.print("`{s}` is an effect calls {s}, so it goes after the type a function returns", .{ e.name, how }),
                try s.print("like `-> void: [{s}]`", .{e.name}),
            );
        }
    }

    // A promise's definition takes the values it's given, as an effect on values does, and is worked out
    // with them where it's promised
    fn read_promise(s: *System, f: *const FnDecl, earlier: []const *const FnDecl) Allocator.Error!void {
        const name = f.defines().?;
        for (f.params) |p| if (!effects.is_compile_time(p.effects)) try s.report(
            try s.print("`{s}` is a value `{s}` is given, so it must be an integer or a `bool`", .{ p.name, name }),
            "a promise has no `symbol<...>`; an effect on a value has one",
        );
        for (f.returns) |e| if (!std.mem.eql(u8, e.name, "void")) {
            try s.report(try s.print("`{s}` defines `{s}`, so it returns nothing", .{ f.name, name }), null);
        };
        if (f.body) |body| if (effects.loops(body)) try s.report(
            try s.print("`{s}` loops, but what `{s}` requires must be worked out at compile time", .{ f.name, name }),
            null,
        );
        if (earlier.len > 0 and earlier[0].params.len != f.params.len) try s.report(
            try s.print("`{s}` and `{s}` both define `{s}`, but take different numbers of values", .{ earlier[0].name, f.name, name }),
            null,
        );
    }

    fn check_promise(s: *System, f: *const FnDecl, e: Effect, definitions: []const *const FnDecl, body: []const Stmt) Allocator.Error!void {
        const shown = try s.print("{f}", .{effects.fmt_effect(e)});
        var ways: std.ArrayList(Way) = .empty;
        for (definitions) |d| {
            if (d.params.len != e.args.len) return s.report(
                try s.print(
                    "`{s}` takes {d} value{s}, but `{s}` gives it {d}",
                    .{ e.name, d.params.len, plural(d.params.len), f.name, e.args.len },
                ),
                null,
            );
            var run: effects.Run = .{ .arena = s.arena, .symbol = "", .every = true };
            for (d.params, e.args) |p, arg| {
                const v = effects.parse_value(arg) orelse return s.report(
                    try s.print("`{s}` in `{s}` isn't known at compile time", .{ arg, shown }),
                    "a promise's values are written as integers, `true` or `false`",
                );
                try run.env.put(s.arena, p.name, v);
            }
            _ = try run.stmts(d.body orelse &.{});
            if (run.failed) |why| return s.report(
                try s.print("`{s}` can't be worked out from `{s}`: {s}", .{ shown, d.name, why }),
                null,
            );
            // Nothing to do for these values, so it's kept wherever it's promised
            if (run.ops.items.len == 0) return;
            try ways.append(s.arena, .{ .definition = d, .ops = run.ops.items });
        }
        s.promise = e;
        s.ways = ways.items;
        const steps = try s.arena.alloc(u16, ways.items.len);
        @memset(steps, 0);
        const end = try s.keep(body, &.{.{ .kept = false, .steps = steps }});
        try s.returning(f, end);
    }

    // Where a function succeeds, it must have kept the promise
    fn returning(s: *System, f: *const FnDecl, paths: []const Keeping) Allocator.Error!void {
        for (paths) |p| {
            if (p.kept) continue;
            const way = s.ways[0];
            var ops: std.ArrayList(u8) = .empty;
            for (way.ops, 0..) |op, i| {
                if (i > 0) try ops.appendSlice(s.arena, ", then ");
                try ops.appendSlice(s.arena, try s.print("`{f}`", .{effects.fmt_expr(op, "", "")}));
            }
            return s.report(
                try s.print("`{s}` promises `{f}`, but it can return without doing it", .{ f.name, effects.fmt_effect(s.promise) }),
                try s.print("do {s}, as `{s}` defines it, or call a function that promises it", .{ ops.items, way.definition.name }),
            );
        }
    }

    fn keep(s: *System, stmts: []const Stmt, start: []const Keeping) Allocator.Error![]const Keeping {
        const place = s.place;
        defer s.place = place;
        var paths = start;
        for (stmts) |stmt| {
            if (paths.len == 0) break;
            switch (stmt) {
                .at => |p| s.place = p,
                .evaluate => |e| {
                    var next: std.ArrayList(Keeping) = .empty;
                    for (paths) |p| try add_keeping(s.arena, &next, try s.keeping(p, e));
                    paths = next.items;
                },
                .if_else => |b| paths = try merge_keeping(
                    s.arena,
                    try s.keep(b.then_body, paths),
                    try s.keep(b.else_body, paths),
                ),
                .loop => |l| paths = try s.keep_loop(l, paths),
                .loop_break, .loop_continue => {
                    const exits = &s.keeping_loops.items[s.keeping_loops.items.len - 1];
                    const list = if (stmt == .loop_break) &exits.breaks else &exits.continues;
                    for (paths) |p| try add_keeping(s.arena, list, p);
                    paths = &.{};
                },
                // A handled call that failed did nothing, so a handler starts where the call never counted
                .call => |c| paths = try merge_keeping(s.arena, paths, try s.keep_handlers(c, paths)),
                .let_call => |c| paths = try merge_keeping(s.arena, paths, try s.keep_handlers(c.call, paths)),
                .ret, .ret_value, .ret_computed => {
                    try s.returning(s.self, paths);
                    paths = &.{};
                },
                .ret_error, .ret_caught => paths = &.{},
                else => {},
            }
        }
        return paths;
    }

    fn keep_handlers(s: *System, c: syntax.Call, paths: []const Keeping) Allocator.Error![]const Keeping {
        var out: []const Keeping = &.{};
        switch (c.on_error) {
            .handle => |body| out = try s.keep(body, paths),
            .cases => |cases| for (cases) |case| {
                out = try merge_keeping(s.arena, out, try s.keep(case.body, paths));
            },
            else => {},
        }
        return out;
    }

    fn keep_loop(s: *System, l: Stmt.Loop, before: []const Keeping) Allocator.Error![]const Keeping {
        try s.keeping_loops.append(s.arena, .{});
        defer _ = s.keeping_loops.pop();
        var top = before;
        var exits: []const Keeping = &.{};
        while (true) {
            const tested = try s.keep(l.condition, top);
            if (!forever(l)) exits = try merge_keeping(s.arena, exits, tested);
            const after = try s.keep(l.body, tested);
            const next = try merge_keeping(
                s.arena,
                try merge_keeping(s.arena, top, after),
                s.keeping_loops.items[s.keeping_loops.items.len - 1].continues.items,
            );
            if (next.len == top.len) break;
            top = next;
        }
        return merge_keeping(s.arena, exits, s.keeping_loops.items[s.keeping_loops.items.len - 1].breaks.items);
    }

    // A call that promises the same keeps it; otherwise each part is one more of what a way of keeping
    // it does. A caught call never counts: where it's handled, it did nothing.
    fn keeping(s: *System, p: Keeping, e: Stmt.Evaluated) Allocator.Error!Keeping {
        if (p.kept) return p;
        var run: effects.Run = .{ .arena = s.arena, .symbol = "" };
        const done = try effects.worked_out(s.arena, e);
        const value = try run.fold(done) orelse done;
        var parts: std.ArrayList(Expr) = .empty;
        try effects.collect(s.arena, &parts, value);
        const steps = try s.arena.dupe(u16, p.steps);
        for (parts.items) |part| {
            if (part == .call and !part.call.handled and s.promises_too(part.call)) return .{ .kept = true };
            for (s.ways, steps) |way, *step| {
                if (effects.same(way.ops[step.*], part, "", "")) step.* += 1;
                if (step.* == way.ops.len) return .{ .kept = true };
            }
        }
        return .{ .kept = false, .steps = steps };
    }

    fn promises_too(s: *System, call: Expr.Called) bool {
        const func = call.func orelse return false;
        for (s.fns) |*callee| {
            if (!std.mem.eql(u8, callee.name, func)) continue;
            for (callee.effects) |e| {
                if (same_promise(e, s.promise)) return true;
            }
        }
        return false;
    }

    // A definition is one list of operations: what's done to its parameters, in order
    fn read_definition(s: *System, f: *const FnDecl) Allocator.Error!?Definition {
        const name = f.defines().?;
        var any: std.ArrayList([]const u8) = .empty;
        for (f.params) |p| {
            if (effects.symbol_of(p.effects) == null) {
                try s.report(
                    try s.print("`{s}` defines `{s}`, which calls can do, so `{s}` must be a `symbol<...>`", .{ f.name, name, p.name }),
                    "a spreading effect takes no values yet; each parameter stands for anything",
                );
                return null;
            }
            try any.append(s.arena, p.name);
        }
        for (f.returns) |e| if (!std.mem.eql(u8, e.name, "void")) {
            try s.report(try s.print("`{s}` defines `{s}`, so it returns nothing", .{ f.name, name }), null);
        };
        var ops: std.ArrayList(Expr) = .empty;
        for (f.body orelse &.{}) |stmt| switch (stmt) {
            .evaluate => |e| {
                if (e.into != null) {
                    try s.report(
                        try s.print(
                            "`{s}` gives `{s}` a value, but what `{s}` does is a list of operations",
                            .{ f.name, e.into.?, name },
                        ),
                        null,
                    );
                    return null;
                }
                try ops.append(s.arena, try effects.worked_out(s.arena, e));
            },
            .if_else, .loop, .choose, .undefined, .ret, .ret_value, .ret_computed, .ret_error, .ret_caught => {
                try s.report(
                    try s.print("`{s}` {s}, but what `{s}` does is one list of operations", .{ f.name, what_it_does(stmt), name }),
                    null,
                );
                return null;
            },
            else => {},
        };
        if (ops.items.len == 0) {
            try s.report(try s.print("`{s}` does nothing, so it can't be told when `{s}` is done", .{ f.name, name }), null);
            return null;
        }
        return .{ .function = f, .ops = ops.items, .any = any.items };
    }

    fn check_undeclared(s: *System, f: *const FnDecl, name: []const u8, definitions: []const Definition, body: []const Stmt) Allocator.Error!void {
        defer s.place = null;
        const help = try s.print("say so after the type it returns, like `-> void: [{s}]`", .{name});
        if (s.callee_with(body, name)) |callee| return s.report(
            try s.print("`{s}` can do `{s}`: it calls `{s}`, which can", .{ f.name, name, callee }),
            help,
        );
        if (try s.done_by(body, definitions)) |d| return s.report(
            try s.print("`{s}` can do `{s}`: it does what `{s}` defines", .{ f.name, name, d.function.name }),
            help,
        );
    }

    // The definition the body does, in order, on one path. `place` is left where it's done.
    fn done_by(s: *System, body: []const Stmt, definitions: []const Definition) Allocator.Error!?Definition {
        for (definitions) |d| {
            s.definition = d;
            s.completed = false;
            const bound = try s.arena.alloc(?Expr, d.any.len);
            @memset(bound, null);
            _ = try s.walk(body, &.{.{ .step = 0, .bound = bound }});
            if (s.completed) {
                s.place = s.completed_at;
                return d;
            }
        }
        return null;
    }

    // A call the body makes, caught or not, to a function that says it can do `name`. `place` is left at it.
    fn callee_with(s: *System, stmts: []const Stmt, name: []const u8) ?[]const u8 {
        for (stmts) |stmt| {
            if (stmt == .at) s.place = stmt.at;
            const found: ?[]const u8 = switch (stmt) {
                .evaluate => |e| s.calls_with(e.value, name),
                .if_else => |b| s.callee_with(b.then_body, name) orelse s.callee_with(b.else_body, name),
                .loop => |l| s.callee_with(l.condition, name) orelse s.callee_with(l.body, name),
                .call => |c| s.handler_callee_with(c, name),
                .let_call => |c| s.handler_callee_with(c.call, name),
                else => null,
            };
            if (found != null) return found;
        }
        return null;
    }

    // A suspending function on a cycle of calls gets its frame from the `Io` each time, so callers need
    // to know that it can fail to. And calls that send to one channel, or receive from it, keep their order.
    fn mark_callees(s: *System, fns: []FnDecl) Allocator.Error!void {
        const calls = try s.arena.alloc([]const usize, fns.len);
        for (fns, calls) |*f, *to| {
            var found: Callees = .empty;
            if (!f.compile_time()) try s.callees(f.body orelse &.{}, &found, f);
            to.* = found.keys();
        }
        for (fns, 0..) |*f, i| {
            var seen: Callees = .empty;
            try s.add_suspending(calls[i], &seen);
            var at: usize = 0;
            while (at < seen.count()) : (at += 1) try s.add_suspending(calls[seen.keys()[at]], &seen);
            f.recurses = f.suspends() and seen.contains(i);
            const name = f.link_name orelse continue;
            for ([_][]const u8{ "quill_channel_send", "quill_channel_end", "quill_stream_send", "quill_stream_end" }) |x| {
                if (std.mem.eql(u8, name, x)) f.sends = true;
            }
            f.receives = std.mem.eql(u8, name, "quill_channel_receive");
        }
        var grew = true;
        while (grew) {
            grew = false;
            for (fns, calls) |*f, to| for (to) |i| {
                // What a call started is its caller's once it ends, if it could give it back
                const starts = fns[i].starts and fns[i].futures;
                if ((!fns[i].sends or f.sends) and (!fns[i].receives or f.receives) and (!starts or f.starts)) continue;
                f.sends = f.sends or fns[i].sends;
                f.receives = f.receives or fns[i].receives;
                f.starts = f.starts or starts;
                grew = true;
            };
        }
    }

    const Callees = std.AutoArrayHashMapUnmanaged(usize, void);

    fn add_suspending(s: *System, from: []const usize, out: *Callees) Allocator.Error!void {
        for (from) |i| if (s.fns[i].suspends() and s.fns[i].body != null) try out.put(s.arena, i, {});
    }

    // The functions a body calls or starts, as where they are in the program
    fn callees(s: *System, stmts: []const Stmt, out: *Callees, from: *FnDecl) Allocator.Error!void {
        for (stmts) |stmt| switch (stmt) {
            .evaluate => |e| {
                var parts: std.ArrayList(Expr) = .empty;
                try effects.collect(s.arena, &parts, e.value);
                for (parts.items) |part| {
                    if (part != .call) continue;
                    const called = s.index_of(part.call.func orelse continue) orelse continue;
                    const i = if (s.fns[called].builtin) |b| switch (b) {
                        .start, .concurrent => |name| blk: {
                            from.starts = true;
                            break :blk s.index_of(name) orelse continue;
                        },
                        else => continue,
                    } else called;
                    try out.put(s.arena, i, {});
                }
            },
            .if_else => |b| {
                try s.callees(b.then_body, out, from);
                try s.callees(b.else_body, out, from);
            },
            .loop => |l| {
                try s.callees(l.condition, out, from);
                try s.callees(l.body, out, from);
            },
            .call => |c| try s.handler_callees(c, out, from),
            .let_call => |c| try s.handler_callees(c.call, out, from),
            else => {},
        };
    }

    fn handler_callees(s: *System, c: syntax.Call, out: *Callees, from: *FnDecl) Allocator.Error!void {
        switch (c.on_error) {
            .handle => |body| try s.callees(body, out, from),
            .cases => |cases| for (cases) |case| try s.callees(case.body, out, from),
            else => {},
        }
    }

    fn index_of(s: *System, name: []const u8) ?usize {
        for (s.fns, 0..) |f, i| if (std.mem.eql(u8, f.name, name)) return i;
        return null;
    }

    fn handler_callee_with(s: *System, c: syntax.Call, name: []const u8) ?[]const u8 {
        switch (c.on_error) {
            .handle => |body| return s.callee_with(body, name),
            .cases => |cases| for (cases) |case| {
                if (s.callee_with(case.body, name)) |callee| return callee;
            },
            else => {},
        }
        return null;
    }

    fn calls_with(s: *System, e: Expr, name: []const u8) ?[]const u8 {
        var parts: std.ArrayList(Expr) = .empty;
        effects.collect(s.arena, &parts, e) catch return null;
        for (parts.items) |part| {
            if (part != .call) continue;
            const func = part.call.func orelse continue;
            for (s.fns) |*callee| {
                if (std.mem.eql(u8, callee.name, func) and callee.has_call_effect(name)) return func;
            }
        }
        return null;
    }

    fn walk(s: *System, stmts: []const Stmt, start: Paths) Allocator.Error!Paths {
        const place = s.place;
        defer s.place = place;
        var paths = start;
        for (stmts) |stmt| {
            if (paths.len == 0) break;
            switch (stmt) {
                .at => |p| s.place = p,
                .evaluate => |e| paths = try s.evaluate(paths, e),
                .if_else => |b| paths = try merge(
                    s.arena,
                    try s.walk(b.then_body, paths),
                    try s.walk(b.else_body, paths),
                ),
                .loop => |l| paths = try s.loop(l, paths),
                .loop_break, .loop_continue => {
                    const exits = &s.loops.items[s.loops.items.len - 1];
                    const list = if (stmt == .loop_break) &exits.breaks else &exits.continues;
                    for (paths) |p| try add(s.arena, list, p);
                    paths = &.{};
                },
                .call => |c| paths = try merge(s.arena, paths, try s.handlers(c, paths)),
                .let_call => |c| paths = try merge(s.arena, paths, try s.handlers(c.call, paths)),
                .ret, .ret_value, .ret_computed, .ret_error, .ret_caught => paths = &.{},
                else => {},
            }
        }
        return paths;
    }

    fn handlers(s: *System, c: syntax.Call, paths: Paths) Allocator.Error!Paths {
        var out: Paths = &.{};
        switch (c.on_error) {
            .handle => |body| out = try s.walk(body, paths),
            .cases => |cases| for (cases) |case| {
                out = try merge(s.arena, out, try s.walk(case.body, paths));
            },
            else => {},
        }
        return out;
    }

    // A pass may or may not run, so the top of the loop sees the paths before it and after every
    // pass, until they stop changing
    fn loop(s: *System, l: Stmt.Loop, before: Paths) Allocator.Error!Paths {
        try s.loops.append(s.arena, .{});
        defer _ = s.loops.pop();
        var top = before;
        var exits: Paths = &.{};
        while (true) {
            const tested = try s.walk(l.condition, top);
            exits = try merge(s.arena, exits, tested);
            const after = try s.walk(l.body, tested);
            const next = try merge(
                s.arena,
                try merge(s.arena, top, after),
                s.loops.items[s.loops.items.len - 1].continues.items,
            );
            if (next.len == top.len) break;
            top = next;
        }
        return merge(s.arena, exits, s.loops.items[s.loops.items.len - 1].breaks.items);
    }

    // A part of what's worked out that matches a path's next operation takes it one further. The path
    // may also not count it, so it stays where it was too.
    fn evaluate(s: *System, start: Paths, e: Stmt.Evaluated) Allocator.Error!Paths {
        const d = s.definition;
        var parts: std.ArrayList(Expr) = .empty;
        try effects.collect(s.arena, &parts, try effects.worked_out(s.arena, e));
        var paths = start;
        for (parts.items) |part| {
            var next: std.ArrayList(Progress) = .empty;
            for (paths) |p| {
                try add(s.arena, &next, p);
                if (p.step == d.ops.len) continue;
                const bound = try s.arena.dupe(?Expr, p.bound);
                if (!matches(&s.links, d.ops[p.step], part, d.any, bound)) continue;
                if (p.step + 1 == d.ops.len and !s.completed) {
                    s.completed = true;
                    s.completed_at = s.place;
                }
                try add(s.arena, &next, .{ .step = p.step + 1, .bound = bound });
            }
            paths = next.items;
        }
        return paths;
    }
};

fn add(arena: Allocator, list: *std.ArrayList(Progress), p: Progress) Allocator.Error!void {
    for (list.items) |q| {
        if (q.eql(p)) return;
    }
    try list.append(arena, p);
}

fn merge(arena: Allocator, a: Paths, b: Paths) Allocator.Error!Paths {
    var out: std.ArrayList(Progress) = .empty;
    for (a) |p| try add(arena, &out, p);
    for (b) |p| try add(arena, &out, p);
    return out.items;
}

fn add_keeping(arena: Allocator, list: *std.ArrayList(Keeping), p: Keeping) Allocator.Error!void {
    for (list.items) |q| {
        if (q.eql(p)) return;
    }
    try list.append(arena, p);
}

fn merge_keeping(arena: Allocator, a: []const Keeping, b: []const Keeping) Allocator.Error![]const Keeping {
    var out: std.ArrayList(Keeping) = .empty;
    for (a) |p| try add_keeping(arena, &out, p);
    for (b) |p| try add_keeping(arena, &out, p);
    return out.items;
}

// `while (true)` is only left by `break`
fn forever(l: Stmt.Loop) bool {
    if (l.condition.len != 1 or l.condition[0] != .evaluate) return false;
    const e = l.condition[0].evaluate.value;
    return e == .literal and e.literal == .boolean and e.literal.boolean;
}

// `audit<1>` and `audit<0x1>` are one promise
fn same_promise(a: Effect, b: Effect) bool {
    if (!std.mem.eql(u8, a.name, b.name) or a.args.len != b.args.len) return false;
    for (a.args, b.args) |x, y| {
        const v = effects.parse_value(x) orelse return false;
        if (!v.eql(effects.parse_value(y) orelse return false)) return false;
    }
    return true;
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

fn what_it_does(stmt: Stmt) []const u8 {
    return switch (stmt) {
        .if_else, .choose => "branches",
        .loop => "loops",
        .undefined => "declares a local",
        else => "returns",
    };
}

// `op` is a definition's, where each of `any` stands for whatever is there in `e`: the same thing
// wherever it's named again in `op`
fn matches(links: *const Links, op: Expr, e: Expr, any: []const []const u8, bound: []?Expr) bool {
    const eql = std.mem.eql;
    if (op == .name) for (any, bound) |name, *b| {
        if (!eql(u8, op.name, name)) continue;
        if (b.*) |earlier| return matches(links, earlier, e, &.{}, &.{});
        b.* = e;
        return true;
    };
    switch (op) {
        .name => |n| return e == .name and eql(u8, n, e.name),
        .literal => |l| {
            if (e != .literal or std.meta.activeTag(l) != std.meta.activeTag(e.literal)) return false;
            return switch (l) {
                .integer => |x| eql(u8, x, e.literal.integer),
                .float => |x| eql(u8, x, e.literal.float),
                .string => |x| eql(u8, x, e.literal.string),
                .char => |x| eql(u8, x, e.literal.char),
                .boolean => |x| x == e.literal.boolean,
                .null => true,
                .tag => |x| eql(u8, x.name, e.literal.tag.name),
            };
        },
        .field => |f| return e == .field and eql(u8, f.name, e.field.name) and matches(
            links,
            f.value,
            e.field.value,
            any,
            bound,
        ),
        .borrow => |b| return e == .borrow and b.exclusive == e.borrow.exclusive and matches(
            links,
            b.value,
            e.borrow.value,
            any,
            bound,
        ),
        .deref => |d| return e == .deref and matches(links, d.*, e.deref.*, any, bound),
        .unary => |u| return e == .unary and eql(u8, u.op, e.unary.op) and matches(
            links,
            u.value,
            e.unary.value,
            any,
            bound,
        ),
        .binary => |b| return e == .binary and eql(u8, b.op, e.binary.op) and
            matches(
                links,
                b.left,
                e.binary.left,
                any,
                bound,
            ) and matches(
            links,
            b.right,
            e.binary.right,
            any,
            bound,
        ),
        .index => |x| return e == .index and matches(
            links,
            x.value,
            e.index.value,
            any,
            bound,
        ) and matches(
            links,
            x.index,
            e.index.index,
            any,
            bound,
        ),
        .part => |x| {
            if (e != .part or !matches(
                links,
                x.value,
                e.part.value,
                any,
                bound,
            ) or !matches(
                links,
                x.start,
                e.part.start,
                any,
                bound,
            )) return false;
            if (x.end == null or e.part.end == null) return x.end == null and e.part.end == null;
            return matches(links, x.end.?, e.part.end.?, any, bound);
        },
        .conversion => |c| return e == .conversion and c.to == e.conversion.to and matches(
            links,
            c.value,
            e.conversion.value,
            any,
            bound,
        ),
        .fallback => |f| return e == .fallback and matches(links, f.value, e.fallback.value, any, bound) and matches(
            links,
            f.other,
            e.fallback.other,
            any,
            bound,
        ),
        .choice => return false,
        .call => |c| {
            if (e != .call) return false;
            const func = c.func orelse return false;
            if (!same_function(links, func, e.call.func orelse return false)) return false;
            if ((c.receiver == null) != (e.call.receiver == null)) return false;
            if (c.receiver) |receiver| if (!matches(links, receiver.*, e.call.receiver.?.*, any, bound)) return false;
            return all_match(links, c.args, e.call.args, any, bound);
        },
        .array_literal => |items| return e == .array_literal and all_match(links, items, e.array_literal, any, bound),
        .struct_literal => |fields| {
            if (e != .struct_literal or fields.len != e.struct_literal.len) return false;
            for (fields, e.struct_literal) |a, b| {
                if (!eql(u8, a.name, b.name) or !matches(links, a.value, b.value, any, bound)) return false;
            }
            return true;
        },
        .other => return false,
    }
}

// An extern is the C function it names, whichever file declares it. An allocator's `create`, `alloc`,
// `dupe` and `realloc` are one function each, whatever type they're for and whether they're an
// arena's: `Allocator.alloc(u8)` is `Allocator.alloc(i64) in an arena`.
fn same_function(links: *const Links, a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    if (links.get(a)) |c| if (links.get(b)) |other| return std.mem.eql(u8, c, other);
    const prefix = syntax.allocator_type ++ ".";
    if (!std.mem.startsWith(u8, a, prefix) or !std.mem.startsWith(u8, b, prefix)) return false;
    const ma = a[prefix.len .. std.mem.indexOfScalar(u8, a, '(') orelse a.len];
    const mb = b[prefix.len .. std.mem.indexOfScalar(u8, b, '(') orelse b.len];
    return std.mem.eql(u8, ma, mb);
}

fn all_match(links: *const Links, a: []const Expr, b: []const Expr, any: []const []const u8, bound: []?Expr) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!matches(links, x, y, any, bound)) return false;
    }
    return true;
}

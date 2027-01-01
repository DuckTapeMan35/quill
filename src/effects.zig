const std = @import("std");
const syntax = @import("syntax.zig");
const Diagnostic = @import("checker.zig").Diagnostic;

const Allocator = std.mem.Allocator;
const Effect = syntax.Effect;
const Expr = syntax.Expr;
const FnDecl = syntax.FnDecl;
const Stmt = syntax.Stmt;
const StructDecl = syntax.StructDecl;

pub fn check(arena: Allocator, structs: []const StructDecl, fns: []const FnDecl, diagnostics: *std.ArrayList(Diagnostic)) Allocator.Error!void {
    var s: System = .{ .arena = arena, .fns = fns, .diagnostics = diagnostics };
    // Spreading effects are on calls, which the calls system checks
    for (fns) |*f| if (f.defines()) |name| if (!f.on_calls()) {
        const d = try s.definitions.getOrPut(arena, name);
        if (!d.found_existing) d.value_ptr.* = .empty;
        try d.value_ptr.append(arena, f);
    };
    for (structs) |st| {
        s.where = try s.print("struct {s}", .{st.name});
        for (st.fields) |field| try s.only_on_values(field.effects);
    }
    for (fns) |*f| {
        s.self = f;
        s.where = try s.print("fn {s}", .{f.name});
        try s.only_on_values(f.returns);
        if (f.defines() != null) {
            if (!f.on_calls()) try s.check_definition(f);
        } else if (f.transition() == null) {
            for (f.params) |p| if (symbol_of(p.effects) != null) {
                try s.report(try s.print("`{s}` is a `symbol<...>`, which only an effect or transition definition has", .{p.name}), null);
            };
        }
        for (f.locals) |local| if (symbol_of(local.effects) != null) {
            try s.report(try s.print("`{s}` is a `symbol<...>`, which only an effect definition's parameters are", .{local.name}), null);
        };
        const body = f.body orelse continue;
        try s.check_calls(body);
        if (f.compile_time()) continue;
        if (f.defines() != null) continue;
        for (f.params) |p| for (p.effects) |e| if (s.definitions.contains(e.name)) {
            try s.check_met(.{ .name = p.name, .effect = e, .local = false });
        };
        for (f.locals) |local| for (local.effects) |e| if (s.definitions.contains(e.name)) {
            try s.check_met(.{ .name = local.name, .effect = e, .local = true });
        };
    }
}

// A value known at compile time: an effect's argument, or what a definition works out from them
pub const Value = union(enum) {
    int: i128,
    boolean: bool,

    pub fn eql(a: Value, b: Value) bool {
        return switch (a) {
            .int => |x| b == .int and b.int == x,
            .boolean => |x| b == .boolean and b.boolean == x,
        };
    }

    fn expr(v: Value, arena: Allocator) Allocator.Error!Expr {
        return switch (v) {
            .int => |x| .{ .literal = .{ .integer = try std.fmt.allocPrint(arena, "{d}", .{x}) } },
            .boolean => |x| .{ .literal = .{ .boolean = x } },
        };
    }
};

// What one definition requires for the values given: the operations on its symbol, in order
const Requirement = struct { definition: *const FnDecl, symbol: []const u8, ops: []const Expr };

// A parameter or local an effect is on
const Tracked = struct { name: []const u8, effect: Effect, local: bool };

// Where one path stands with a tracked value: how far it is through each definition's requirement
const Progress = struct {
    status: enum { absent, active, lost, done },
    steps: []const u16,
    lost_at: ?syntax.Place = null, // the statement that gave it a new value

    fn eql(a: Progress, b: Progress) bool {
        return a.status == b.status and std.mem.eql(u16, a.steps, b.steps);
    }
};

const Paths = []const Progress;

const LoopExits = struct { breaks: std.ArrayList(Progress) = .empty, continues: std.ArrayList(Progress) = .empty };

const System = struct {
    arena: Allocator,
    fns: []const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
    definitions: std.StringArrayHashMapUnmanaged(std.ArrayList(*const FnDecl)) = .empty,
    self: *const FnDecl = undefined,
    where: []const u8 = "",
    place: ?syntax.Place = null, // the statement being checked
    // While a function is checked against one tracked value
    tracked: Tracked = undefined,
    requirements: []const Requirement = &.{},
    loops: std.ArrayList(LoopExits) = .empty,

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

    fn only_on_values(s: *System, effects: []const Effect) Allocator.Error!void {
        for (effects) |e| if (s.definitions.contains(e.name)) {
            try s.report(try s.print("`{s}` can only be put on parameters and locals for now", .{e.name}), null);
        };
    }

    fn check_definition(s: *System, f: *const FnDecl) Allocator.Error!void {
        const name = f.defines().?;
        var symbols: usize = 0;
        for (f.params) |p| {
            if (symbol_of(p.effects) != null) {
                symbols += 1;
                continue;
            }
            if (!is_compile_time(p.effects)) try s.report(
                try s.print("`{s}` is a value the effect is given, so it must be an integer or a `bool`", .{p.name}),
                null,
            );
        }
        if (symbols != 1) try s.report(
            try s.print("`{s}` defines `{s}`, so it needs one `symbol<...>` parameter: the value the effect is put on", .{ f.name, name }),
            null,
        ) else if (symbol_of(f.params[0].effects) == null) try s.report(
            try s.print("`{s}`'s `symbol<...>` parameter comes first, before the values `{s}` is given", .{ f.name, name }),
            null,
        );
        for (f.returns) |e| if (!std.mem.eql(u8, e.name, "void")) {
            try s.report(try s.print("`{s}` defines `{s}`, so it returns nothing", .{ f.name, name }), null);
        };
        if (f.body) |body| if (loops(body)) try s.report(
            try s.print("`{s}` loops, but what `{s}` requires must be worked out at compile time", .{ f.name, name }),
            null,
        );
        // Every definition of an effect takes the same values
        const first = s.definitions.get(name).?.items[0];
        if (first != f and values_of(first).len != values_of(f).len) try s.report(
            try s.print("`{s}` and `{s}` both define `{s}`, but take different numbers of values", .{ first.name, f.name, name }),
            null,
        );
    }

    // A definition only exists at compile time
    fn check_calls(s: *System, stmts: []const Stmt) Allocator.Error!void {
        const place = s.place;
        defer s.place = place;
        for (stmts) |stmt| switch (stmt) {
            .at => |p| s.place = p,
            .evaluate => |e| {
                var parts: std.ArrayList(Expr) = .empty;
                try collect(s.arena, &parts, e.value);
                for (parts.items) |part| if (part == .call) if (part.call.func) |func| if (s.find_fn(func)) |callee| if (callee.defines()) |name| {
                    try s.report(
                        try s.print("`{s}` defines the effect `{s}`, so it only exists at compile time and can't be called", .{ func, name }),
                        null,
                    );
                };
            },
            .if_else => |b| {
                try s.check_calls(b.then_body);
                try s.check_calls(b.else_body);
            },
            .loop => |l| {
                try s.check_calls(l.condition);
                try s.check_calls(l.body);
            },
            .choose => |c| for (c.arms) |arm| try s.check_calls(arm.body),
            .call => |c| try s.check_handler_calls(c),
            .let_call => |c| try s.check_handler_calls(c.call),
            else => {},
        };
    }

    fn check_handler_calls(s: *System, c: syntax.Call) Allocator.Error!void {
        switch (c.on_error) {
            .handle => |body| try s.check_calls(body),
            .cases => |cases| for (cases) |case| try s.check_calls(case.body),
            else => {},
        }
    }

    fn find_fn(s: *System, name: []const u8) ?*const FnDecl {
        for (s.fns) |*f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }

    // What each definition of `e` requires, for the values `e` gives. Null when that was reported.
    fn requirements_of(s: *System, e: Effect) Allocator.Error!?[]const Requirement {
        var out: std.ArrayList(Requirement) = .empty;
        for (s.definitions.get(e.name).?.items) |d| {
            const values = values_of(d);
            if (values.len != e.args.len) {
                try s.report(
                    try s.print("`{f}` gives {d} values, but `{s}` takes {d}", .{ fmt_effect(e), e.args.len, d.name, values.len }),
                    null,
                );
                return null;
            }
            var run: Run = .{ .arena = s.arena, .symbol = symbol_param(d) orelse return null };
            for (values, e.args) |p, arg| {
                const v = parse_value(arg) orelse {
                    try s.report(
                        try s.print("`{s}` in `{f}` isn't known at compile time", .{ arg, fmt_effect(e) }),
                        "give it an integer, or `true` or `false`",
                    );
                    return null;
                };
                try run.env.put(s.arena, p.name, v);
            }
            _ = try run.stmts(d.body orelse &.{});
            if (run.failed) |why| {
                try s.report(try s.print("`{f}` can't be worked out from `{s}`: {s}", .{ fmt_effect(e), d.name, why }), null);
                return null;
            }
            try out.append(s.arena, .{ .definition = d, .symbol = run.symbol, .ops = run.ops.items });
        }
        return out.items;
    }

    // Every path that succeeds must have done what one of the definitions requires
    fn check_met(s: *System, tracked: Tracked) Allocator.Error!void {
        s.tracked = tracked;
        s.requirements = try s.requirements_of(tracked.effect) orelse return;
        const start: Progress = .{
            .status = if (tracked.local) .absent else .active,
            .steps = try s.arena.alloc(u16, s.requirements.len),
        };
        @memset(@constCast(start.steps), 0);
        const end = try s.walk(s.self.body.?, &.{try s.settled(start)});
        s.place = s.self.declared(tracked.name);
        defer s.place = null;
        try s.check_paths(end);
    }

    fn check_paths(s: *System, paths: Paths) Allocator.Error!void {
        const t = s.tracked;
        for (paths) |p| switch (p.status) {
            .absent, .done => {},
            .active => try s.report(
                try s.print("`{s}` says `{s}` is `{f}`, but it can return without doing it", .{ s.self.name, t.name, fmt_effect(t.effect) }),
                try s.needed(),
            ),
            .lost => {
                const place = s.place;
                defer s.place = place;
                s.place = p.lost_at;
                try s.report(
                    try s.print("`{s}` is given a new value before `{f}` is done to it", .{ t.name, fmt_effect(t.effect) }),
                    try s.needed(),
                );
            },
        };
    }

    fn needed(s: *System) Allocator.Error![]const u8 {
        const r = s.requirements[0];
        var ops: std.ArrayList(u8) = .empty;
        for (r.ops, 0..) |op, i| {
            if (i > 0) try ops.appendSlice(s.arena, ", then ");
            try ops.appendSlice(s.arena, try s.print("`{f}`", .{fmt_expr(op, r.symbol, s.tracked.name)}));
        }
        return s.print("do {s}, as `{s}` defines it", .{ ops.items, r.definition.name });
    }

    // A path that did all of some definition's requirement is done
    fn settled(s: *System, p: Progress) Allocator.Error!Progress {
        if (p.status != .active) return p;
        for (s.requirements, p.steps) |r, step| {
            if (step == r.ops.len) return .{ .status = .done, .steps = p.steps };
        }
        return p;
    }

    fn walk(s: *System, stmts: []const Stmt, start: Paths) Allocator.Error!Paths {
        const place = s.place;
        defer s.place = place;
        var paths = start;
        for (stmts) |stmt| {
            if (paths.len == 0) break;
            switch (stmt) {
                .at => |p| s.place = p,
                .evaluate => |e| {
                    var next: std.ArrayList(Progress) = .empty;
                    for (paths) |p| try add(s.arena, &next, try s.evaluate(p, e));
                    paths = next.items;
                },
                .if_else => |b| paths = try merge(
                    s.arena,
                    try s.walk(b.then_body, paths),
                    try s.walk(b.else_body, paths),
                ),
                .loop => |l| paths = try s.loop(l, paths),
                .loop_break => {
                    for (paths) |p| try add(s.arena, &s.loops.items[s.loops.items.len - 1].breaks, p);
                    paths = &.{};
                },
                .loop_continue => {
                    for (paths) |p| try add(s.arena, &s.loops.items[s.loops.items.len - 1].continues, p);
                    paths = &.{};
                },
                .call => |c| paths = try s.handlers(c, paths),
                .let_call => |c| paths = try s.handlers(c.call, paths),
                .ret, .ret_value, .ret_computed => {
                    try s.check_paths(paths);
                    paths = &.{};
                },
                .ret_error, .ret_caught => paths = &.{},
                else => {},
            }
        }
        return paths;
    }

    // A handler starts where the failed call was undone, which the paths already are, since a
    // handled call never counts
    fn handlers(s: *System, c: syntax.Call, paths: Paths) Allocator.Error!Paths {
        var out = paths;
        switch (c.on_error) {
            .handle => |body| out = try merge(s.arena, out, try s.walk(body, paths)),
            .cases => |cases| for (cases) |case| {
                out = try merge(s.arena, out, try s.walk(case.body, paths));
            },
            else => {},
        }
        return out;
    }

    // A pass may or may not run, so the paths at the top are those before it and after every pass,
    // until they stop changing
    fn loop(s: *System, l: Stmt.Loop, before: Paths) Allocator.Error!Paths {
        try s.loops.append(s.arena, .{});
        defer _ = s.loops.pop();
        var top = before;
        var exits: Paths = &.{};
        while (true) {
            const tested = try s.walk(l.condition, top);
            exits = try merge(s.arena, exits, tested);
            const after = try s.walk(l.body, tested);
            const exits_now = &s.loops.items[s.loops.items.len - 1];
            const next = try merge(s.arena, try merge(s.arena, top, after), exits_now.continues.items);
            if (next.len == top.len) break;
            top = next;
        }
        return merge(s.arena, exits, s.loops.items[s.loops.items.len - 1].breaks.items);
    }

    fn evaluate(s: *System, p: Progress, e: Stmt.Evaluated) Allocator.Error!Progress {
        const t = s.tracked;
        var now = p;
        if (now.status == .active) {
            var run: Run = .{ .arena = s.arena, .symbol = "" };
            const done = try worked_out(s.arena, e);
            const value = try run.fold(done) orelse done;
            var parts: std.ArrayList(Expr) = .empty;
            try collect(s.arena, &parts, value);
            if (try s.passed_on(parts.items)) return .{ .status = .done, .steps = now.steps };
            const steps = try s.arena.dupe(u16, now.steps);
            for (s.requirements, steps) |r, *step| {
                for (parts.items) |part| {
                    if (step.* < r.ops.len and same(r.ops[step.*], part, r.symbol, t.name)) step.* += 1;
                }
            }
            now = try s.settled(.{ .status = .active, .steps = steps });
        }
        const into = e.into orelse return now;
        if (!std.mem.eql(u8, into, t.name)) return now;
        // A local declared without a value takes on the effect with its first one
        if (e.declares or now.status == .absent) {
            const fresh = try s.arena.alloc(u16, s.requirements.len);
            @memset(fresh, 0);
            return s.settled(.{ .status = .active, .steps = fresh });
        }
        if (now.status != .active) return now;
        return .{ .status = .lost, .steps = now.steps, .lost_at = s.place };
    }

    // `g(y)`, where `g`'s parameter has the same effect with the same values, promises to do it
    fn passed_on(s: *System, parts: []const Expr) Allocator.Error!bool {
        const t = s.tracked;
        for (parts) |part| {
            if (part != .call) continue;
            const callee = s.find_fn(part.call.func orelse continue) orelse continue;
            const skip: usize = if (part.call.receiver != null) 1 else 0;
            for (part.call.args, 0..) |arg, i| {
                if (i + skip >= callee.params.len) break;
                if (!names(arg, t.name)) continue;
                for (callee.params[i + skip].effects) |e| {
                    if (same_effect(e, t.effect)) return true;
                }
            }
        }
        return false;
    }
};

// Works out a definition at compile time
pub const Run = struct {
    arena: Allocator,
    symbol: []const u8,
    every: bool = false,
    env: std.StringHashMapUnmanaged(Value) = .empty,
    ops: std.ArrayList(Expr) = .empty,
    failed: ?[]const u8 = null,

    fn print(r: *Run, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(r.arena, fmt, args);
    }

    // False once a `return` ends it
    pub fn stmts(r: *Run, list: []const Stmt) Allocator.Error!bool {
        for (list) |stmt| {
            if (r.failed != null) return false;
            switch (stmt) {
                .evaluate => |e| {
                    const value = try r.fold(try worked_out(r.arena, e)) orelse return false;
                    if (e.into) |name| {
                        if (std.mem.eql(u8, name, r.symbol)) return r.fail(try r.print("it assigns `{s}`", .{name}));
                        const v = constant(value) orelse return r.fail(try r.unknown(name));
                        try r.env.put(r.arena, name, v);
                    } else if ((r.every and constant(value) == null) or mentions(value, r.symbol)) try r.ops.append(r.arena, value);
                },
                .if_else => |b| {
                    const condition = try r.fold(b.condition orelse continue) orelse return false;
                    const v = constant(condition) orelse return r.fail(try r.on_unknown("branches"));
                    if (!try r.stmts(if (v == .boolean and v.boolean) b.then_body else b.else_body)) return false;
                },
                .choose => |c| {
                    const value = try r.fold(c.value) orelse return false;
                    const v = constant(value) orelse return r.fail(try r.on_unknown("switches"));
                    const arm = try r.arm_for(c, v) orelse return r.fail(try r.print("its `switch` has no arm for `{f}`", .{fmt_value(v)}));
                    if (!try r.stmts(arm.body)) return false;
                },
                .ret, .ret_value, .ret_computed, .ret_error, .ret_caught => return false,
                else => {},
            }
        }
        return true;
    }

    fn unknown(r: *Run, name: []const u8) Allocator.Error![]const u8 {
        if (r.every) return r.print("`{s}` is only known at run time", .{name});
        return r.print("`{s}` is worked out from `{s}`, which is only known at run time", .{ name, r.symbol });
    }

    fn on_unknown(r: *Run, how: []const u8) Allocator.Error![]const u8 {
        if (r.every) return r.print("it {s} on what's only known at run time", .{how});
        return r.print("it {s} on `{s}`, which is only known at run time", .{ how, r.symbol });
    }

    fn arm_for(r: *Run, c: Stmt.Choose, v: Value) Allocator.Error!?Stmt.Arm {
        var otherwise: ?Stmt.Arm = null;
        for (c.arms) |arm| {
            if (arm.patterns.len == 0) otherwise = arm;
            for (arm.patterns) |pattern| {
                const folded = try r.fold(pattern) orelse return null;
                if (constant(folded)) |p| if (p.eql(v)) return arm;
            }
        }
        return otherwise;
    }

    fn fail(r: *Run, why: []const u8) bool {
        if (r.failed == null) r.failed = why;
        return false;
    }

    // `e` with everything known at compile time worked out. Null when that fails.
    pub fn fold(r: *Run, e: Expr) Allocator.Error!?Expr {
        const arena = r.arena;
        switch (e) {
            .name => |n| return if (r.env.get(n)) |v| try v.expr(arena) else e,
            .literal => |l| return switch (l) {
                .integer => |digits| if (parse_int(digits)) |x| try (Value{ .int = x }).expr(arena) else e,
                else => e,
            },
            .unary => |u| {
                const value = try r.fold(u.value) orelse return null;
                if (constant(value)) |v| {
                    if (std.mem.eql(u8, u.op, "-") and v == .int) {
                        const negated = std.math.negate(v.int) catch {
                            _ = r.fail("a value overflows");
                            return null;
                        };
                        return try (Value{ .int = negated }).expr(arena);
                    }
                    if (std.mem.eql(u8, u.op, "!") and v == .boolean) return try (Value{ .boolean = !v.boolean }).expr(arena);
                }
                const out = try arena.create(Expr.Unary);
                out.* = .{ .op = u.op, .value = value };
                return .{ .unary = out };
            },
            .binary => |b| {
                const left = try r.fold(b.left) orelse return null;
                const right = try r.fold(b.right) orelse return null;
                if (constant(left)) |x| if (constant(right)) |y| {
                    const v = try r.compute(b.op, x, y) orelse return null;
                    return try v.expr(arena);
                };
                const out = try arena.create(Expr.Binary);
                out.* = .{ .op = b.op, .left = left, .right = right };
                return .{ .binary = out };
            },
            .field => |f| {
                const out = try arena.create(Expr.Field);
                out.* = .{ .value = try r.fold(f.value) orelse return null, .name = f.name };
                return .{ .field = out };
            },
            .borrow => |b| {
                const out = try arena.create(Expr.Borrowed);
                out.* = .{ .value = try r.fold(b.value) orelse return null, .exclusive = b.exclusive };
                return .{ .borrow = out };
            },
            .deref => |d| {
                const out = try arena.create(Expr);
                out.* = try r.fold(d.*) orelse return null;
                return .{ .deref = out };
            },
            .index => |x| {
                const out = try arena.create(Expr.Index);
                out.* = .{ .value = try r.fold(x.value) orelse return null, .index = try r.fold(x.index) orelse return null };
                return .{ .index = out };
            },
            .part => |x| {
                const out = try arena.create(Expr.Part);
                out.* = .{
                    .value = try r.fold(x.value) orelse return null,
                    .start = try r.fold(x.start) orelse return null,
                    .end = if (x.end) |end| try r.fold(end) orelse return null else null,
                };
                return .{ .part = out };
            },
            .conversion => |c| {
                const value = try r.fold(c.value) orelse return null;
                if (c.to == .int_cast and constant(value) != null) return value;
                const out = try arena.create(Expr.Conversion);
                out.* = .{ .to = c.to, .value = value };
                return .{ .conversion = out };
            },
            .fallback => |f| {
                const out = try arena.create(Expr.Fallback);
                out.* = .{ .value = try r.fold(f.value) orelse return null, .other = try r.fold(f.other) orelse return null };
                return .{ .fallback = out };
            },
            // Known at compile time, a `switch` is what its arm gives
            .choice => |c| {
                const value = try r.fold(c.value) orelse return null;
                const v = constant(value) orelse return e;
                var otherwise: ?Expr = null;
                for (c.arms) |arm| {
                    if (arm.patterns.len == 0) otherwise = arm.gives;
                    for (arm.patterns) |pattern| {
                        const folded = try r.fold(pattern) orelse return null;
                        if (constant(folded)) |p| if (p.eql(v)) return r.fold(arm.gives orelse return e);
                    }
                }
                return r.fold(otherwise orelse return e);
            },
            .call => |c| {
                var out = c;
                out.args = try r.fold_all(c.args) orelse return null;
                if (c.receiver) |receiver| {
                    const folded = try arena.create(Expr);
                    folded.* = try r.fold(receiver.*) orelse return null;
                    out.receiver = folded;
                }
                return .{ .call = out };
            },
            .array_literal => |items| return .{ .array_literal = try r.fold_all(items) orelse return null },
            .other => |items| return .{ .other = try r.fold_all(items) orelse return null },
            .struct_literal => |fields| {
                const out = try arena.alloc(Expr.FieldValue, fields.len);
                for (fields, out) |f, *o| o.* = .{ .name = f.name, .value = try r.fold(f.value) orelse return null };
                return .{ .struct_literal = out };
            },
        }
    }

    fn fold_all(r: *Run, items: []const Expr) Allocator.Error!?[]const Expr {
        const out = try r.arena.alloc(Expr, items.len);
        for (items, out) |item, *o| o.* = try r.fold(item) orelse return null;
        return out;
    }

    fn compute(r: *Run, op: []const u8, x: Value, y: Value) Allocator.Error!?Value {
        const eql = std.mem.eql;
        if (x == .boolean and y == .boolean) {
            if (eql(u8, op, "&&")) return .{ .boolean = x.boolean and y.boolean };
            if (eql(u8, op, "||")) return .{ .boolean = x.boolean or y.boolean };
            if (eql(u8, op, "==")) return .{ .boolean = x.boolean == y.boolean };
            if (eql(u8, op, "!=")) return .{ .boolean = x.boolean != y.boolean };
        }
        if (x == .int and y == .int) {
            const a = x.int;
            const b = y.int;
            if (eql(u8, op, "==")) return .{ .boolean = a == b };
            if (eql(u8, op, "!=")) return .{ .boolean = a != b };
            if (eql(u8, op, "<")) return .{ .boolean = a < b };
            if (eql(u8, op, ">")) return .{ .boolean = a > b };
            if (eql(u8, op, "<=")) return .{ .boolean = a <= b };
            if (eql(u8, op, ">=")) return .{ .boolean = a >= b };
            if ((eql(u8, op, "/") or eql(u8, op, "%")) and b == 0) {
                _ = r.fail("it divides by zero");
                return null;
            }
            const result = if (eql(u8, op, "+"))
                @addWithOverflow(a, b)
            else if (eql(u8, op, "-"))
                @subWithOverflow(a, b)
            else if (eql(u8, op, "*"))
                @mulWithOverflow(a, b)
            else if (eql(u8, op, "/"))
                .{ @divTrunc(a, b), @as(u1, 0) }
            else if (eql(u8, op, "%"))
                .{ @rem(a, b), @as(u1, 0) }
            else {
                _ = r.fail(try r.print("`{s}` can't be worked out at compile time", .{op}));
                return null;
            };
            if (result[1] != 0) {
                _ = r.fail("a value overflows");
                return null;
            }
            return .{ .int = result[0] };
        }
        _ = r.fail(try r.print("`{s}` can't be worked out at compile time on these values", .{op}));
        return null;
    }
};

// `m.held = true;` works out `m.held = true`, rather than `true` alone
pub fn worked_out(arena: Allocator, e: Stmt.Evaluated) Allocator.Error!Expr {
    const target = e.writes orelse return e.value;
    const out = try arena.create(Expr.Binary);
    out.* = .{ .op = "=", .left = target, .right = e.value };
    return .{ .binary = out };
}

fn constant(e: Expr) ?Value {
    if (e != .literal) return null;
    return switch (e.literal) {
        .integer => |digits| if (parse_int(digits)) |x| .{ .int = x } else null,
        .boolean => |b| .{ .boolean = b },
        else => null,
    };
}

fn parse_int(written: []const u8) ?i128 {
    var digits: [64]u8 = undefined;
    var n: usize = 0;
    for (written) |c| {
        if (c == '_' or c == ' ') continue;
        if (n == digits.len) return null;
        digits[n] = c;
        n += 1;
    }
    return syntax.integer_value(i128, digits[0..n]);
}

// `100`, `-5`, `true`
pub fn parse_value(written: []const u8) ?Value {
    if (std.mem.eql(u8, written, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, written, "false")) return .{ .boolean = false };
    return .{ .int = parse_int(written) orelse return null };
}

fn same_effect(a: Effect, b: Effect) bool {
    if (!std.mem.eql(u8, a.name, b.name) or a.args.len != b.args.len) return false;
    for (a.args, b.args) |x, y| {
        const vx = parse_value(x) orelse return false;
        const vy = parse_value(y) orelse return false;
        if (!vx.eql(vy)) return false;
    }
    return true;
}

pub fn symbol_of(effects: []const Effect) ?Effect {
    for (effects) |e| {
        if (std.mem.eql(u8, e.name, "symbol")) return e;
    }
    return null;
}

fn symbol_param(d: *const FnDecl) ?[]const u8 {
    for (d.params) |p| {
        if (symbol_of(p.effects) != null) return p.name;
    }
    return null;
}

// The parameters a definition is given values for: all but its symbol, which comes first
fn values_of(d: *const FnDecl) []const syntax.Param {
    if (d.params.len > 0 and symbol_of(d.params[0].effects) != null) return d.params[1..];
    return d.params;
}

pub fn is_compile_time(effects: []const Effect) bool {
    for (effects) |e| {
        if (syntax.int_types.has(e.name) or std.mem.eql(u8, e.name, "bool")) return true;
    }
    return false;
}

pub fn loops(stmts: []const Stmt) bool {
    for (stmts) |stmt| switch (stmt) {
        .loop => return true,
        .if_else => |b| if (loops(b.then_body) or loops(b.else_body)) return true,
        .choose => |c| for (c.arms) |arm| {
            if (loops(arm.body)) return true;
        },
        else => {},
    };
    return false;
}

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

pub fn names(e: Expr, name: []const u8) bool {
    return switch (e) {
        .name => |n| std.mem.eql(u8, n, name),
        .borrow => |b| names(b.value, name),
        else => false,
    };
}

pub fn mentions(e: Expr, name: []const u8) bool {
    return switch (e) {
        .name => |n| std.mem.eql(u8, n, name),
        .literal => false,
        .field => |f| mentions(f.value, name),
        .borrow => |b| mentions(b.value, name),
        .deref => |d| mentions(d.*, name),
        .unary => |u| mentions(u.value, name),
        .binary => |b| mentions(b.left, name) or mentions(b.right, name),
        .index => |x| mentions(x.value, name) or mentions(x.index, name),
        .part => |x| mentions(
            x.value,
            name,
        ) or mentions(
            x.start,
            name,
        ) or (if (x.end) |end| mentions(
            end,
            name,
        ) else false),
        .conversion => |c| mentions(c.value, name),
        .fallback => |f| mentions(f.value, name) or mentions(f.other, name),
        .choice => |c| mentions(c.value, name) or for (c.arms) |arm| {
            if (arm.gives) |g| if (mentions(g, name)) break true;
        } else false,
        .call => |c| any_mentions(c.args, name) or (if (c.receiver) |receiver| mentions(receiver.*, name) else false),
        .array_literal, .other => |items| any_mentions(items, name),
        .struct_literal => |fields| for (fields) |f| {
            if (mentions(f.value, name)) break true;
        } else false,
    };
}

fn any_mentions(items: []const Expr, name: []const u8) bool {
    for (items) |item| {
        if (mentions(item, name)) return true;
    }
    return false;
}

// Every part of `e`, in the order it's worked out: what a part is made of comes before it
pub fn collect(arena: Allocator, out: *std.ArrayList(Expr), e: Expr) Allocator.Error!void {
    switch (e) {
        .name, .literal => {},
        .field => |f| try collect(arena, out, f.value),
        .borrow => |b| try collect(arena, out, b.value),
        .deref => |d| try collect(arena, out, d.*),
        .unary => |u| try collect(arena, out, u.value),
        .binary => |b| {
            try collect(arena, out, b.left);
            try collect(arena, out, b.right);
        },
        .index => |x| {
            try collect(arena, out, x.value);
            try collect(arena, out, x.index);
        },
        .part => |x| {
            try collect(arena, out, x.value);
            try collect(arena, out, x.start);
            if (x.end) |end| try collect(arena, out, end);
        },
        .conversion => |c| try collect(arena, out, c.value),
        .fallback => |f| {
            try collect(arena, out, f.value);
            try collect(arena, out, f.other);
        },
        .choice => |c| {
            try collect(arena, out, c.value);
            for (c.arms) |arm| if (arm.gives) |g| try collect(arena, out, g);
        },
        .call => |c| {
            if (c.receiver) |receiver| try collect(arena, out, receiver.*);
            for (c.args) |arg| try collect(arena, out, arg);
        },
        .array_literal, .other => |items| for (items) |item| try collect(arena, out, item),
        .struct_literal => |fields| for (fields) |f| try collect(arena, out, f.value),
    }
    try out.append(arena, e);
}

// `op` is a definition's, with `symbol` where `target` must be in `e`. `x` and `&mut x` pass the same
// value: which one a function writes depends on whether it holds a reference to it.
pub fn same(op: Expr, e: Expr, symbol: []const u8, target: []const u8) bool {
    const eql = std.mem.eql;
    switch (op) {
        .name => |n| {
            if (eql(u8, n, symbol)) return names(e, target);
            return e == .name and eql(u8, e.name, n);
        },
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
        .field => |f| return e == .field and eql(
            u8,
            f.name,
            e.field.name,
        ) and same(
            f.value,
            e.field.value,
            symbol,
            target,
        ),
        .borrow => |b| {
            if (b.value == .name and eql(u8, b.value.name, symbol) and e == .name) return eql(u8, e.name, target);
            return e == .borrow and b.exclusive == e.borrow.exclusive and same(b.value, e.borrow.value, symbol, target);
        },
        .deref => |d| return e == .deref and same(d.*, e.deref.*, symbol, target),
        .unary => |u| return e == .unary and eql(u8, u.op, e.unary.op) and same(u.value, e.unary.value, symbol, target),
        .binary => |b| return e == .binary and eql(u8, b.op, e.binary.op) and
            same(b.left, e.binary.left, symbol, target) and same(b.right, e.binary.right, symbol, target),
        .index => |x| return e == .index and same(
            x.value,
            e.index.value,
            symbol,
            target,
        ) and same(
            x.index,
            e.index.index,
            symbol,
            target,
        ),
        .part => |x| {
            if (e != .part or !same(
                x.value,
                e.part.value,
                symbol,
                target,
            ) or !same(
                x.start,
                e.part.start,
                symbol,
                target,
            )) return false;
            if (x.end == null or e.part.end == null) return x.end == null and e.part.end == null;
            return same(x.end.?, e.part.end.?, symbol, target);
        },
        .conversion => |c| return e == .conversion and c.to == e.conversion.to and same(
            c.value,
            e.conversion.value,
            symbol,
            target,
        ),
        .fallback => |f| return e == .fallback and same(
            f.value,
            e.fallback.value,
            symbol,
            target,
        ) and same(
            f.other,
            e.fallback.other,
            symbol,
            target,
        ),
        .choice => return false,
        // A call that's caught may have been undone where it failed, so it never counts
        .call => |c| {
            if (e != .call or e.call.handled) return false;
            const func = c.func orelse return false;
            if (!eql(u8, func, e.call.func orelse return false)) return false;
            if ((c.receiver == null) != (e.call.receiver == null)) return false;
            if (c.receiver) |receiver| if (!same(receiver.*, e.call.receiver.?.*, symbol, target)) return false;
            return all_same(c.args, e.call.args, symbol, target);
        },
        .array_literal => |items| return e == .array_literal and all_same(items, e.array_literal, symbol, target),
        .struct_literal => |fields| {
            if (e != .struct_literal or fields.len != e.struct_literal.len) return false;
            for (fields, e.struct_literal) |a, b| {
                if (!eql(u8, a.name, b.name) or !same(a.value, b.value, symbol, target)) return false;
            }
            return true;
        },
        .other => return false,
    }
}

fn all_same(a: []const Expr, b: []const Expr, symbol: []const u8, target: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!same(x, y, symbol, target)) return false;
    }
    return true;
}

pub fn fmt_effect(e: Effect) std.fmt.Alt(Effect, write_effect) {
    return .{ .data = e };
}

fn write_effect(e: Effect, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll(e.name);
    if (e.args.len == 0) return;
    try w.writeAll("<");
    for (e.args, 0..) |arg, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(arg);
    }
    try w.writeAll(">");
}

pub fn fmt_value(v: Value) std.fmt.Alt(Value, write_value) {
    return .{ .data = v };
}

fn write_value(v: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (v) {
        .int => |x| try w.print("{d}", .{x}),
        .boolean => |x| try w.writeAll(if (x) "true" else "false"),
    }
}

const Shown = struct { e: Expr, symbol: []const u8, target: []const u8 };

// A definition's operation as the function must write it, with `target` for `symbol`
pub fn fmt_expr(e: Expr, symbol: []const u8, target: []const u8) std.fmt.Alt(Shown, write_expr) {
    return .{ .data = .{ .e = e, .symbol = symbol, .target = target } };
}

fn write_expr(x: Shown, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const sub = struct {
        fn of(e: Expr, parent: Shown) Shown {
            return .{ .e = e, .symbol = parent.symbol, .target = parent.target };
        }
    }.of;
    switch (x.e) {
        .name => |n| try w.writeAll(if (std.mem.eql(u8, n, x.symbol)) x.target else n),
        .literal => |l| switch (l) {
            .integer, .float, .string, .char => |text| try w.writeAll(text),
            .boolean => |b| try w.writeAll(if (b) "true" else "false"),
            .null => try w.writeAll("null"),
            .tag => |t| if (t.of) |of| try w.print("{s}.{s}", .{ of, t.name }) else try w.print(".{s}", .{t.name}),
        },
        .field => |f| try w.print("{f}.{s}", .{ fmt_shown(sub(f.value, x)), f.name }),
        .borrow => |b| try w.print("&{s}{f}", .{ if (b.exclusive) "mut " else "", fmt_shown(sub(b.value, x)) }),
        .deref => |d| try w.print("{f}.*", .{fmt_shown(sub(d.*, x))}),
        .unary => |u| try w.print("{s}{f}", .{ u.op, fmt_shown(sub(u.value, x)) }),
        .binary => |b| {
            try write_operand(sub(b.left, x), w);
            try w.print(" {s} ", .{b.op});
            if (std.mem.eql(u8, b.op, "=")) return write_expr(sub(b.right, x), w);
            try write_operand(sub(b.right, x), w);
        },
        .index => |i| try w.print("{f}[{f}]", .{ fmt_shown(sub(i.value, x)), fmt_shown(sub(i.index, x)) }),
        .part => |p| {
            try w.print("{f}[{f}..", .{ fmt_shown(sub(p.value, x)), fmt_shown(sub(p.start, x)) });
            if (p.end) |end| try write_expr(sub(end, x), w);
            try w.writeAll("]");
        },
        .conversion => |c| try w.print("{s}({f})", .{ c.name(), fmt_shown(sub(c.value, x)) }),
        .fallback => |f| try w.print("{f} orelse {f}", .{ fmt_shown(sub(f.value, x)), fmt_shown(sub(f.other, x)) }),
        .choice => |c| try w.print("switch ({f}) {{ ... }}", .{fmt_shown(sub(c.value, x))}),
        .call => |c| {
            const func = c.func orelse "?";
            if (c.receiver) |receiver| {
                const method = func[(std.mem.lastIndexOfScalar(u8, func, '.') orelse 0) + 1 ..];
                try w.print("{f}.{s}(", .{ fmt_shown(sub(receiver.*, x)), method });
            } else try w.print("{s}(", .{func});
            for (c.args, 0..) |arg, i| {
                if (i > 0) try w.writeAll(", ");
                try write_expr(sub(arg, x), w);
            }
            try w.writeAll(")");
        },
        .array_literal => |items| {
            try w.writeAll(".{ ");
            for (items, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try write_expr(sub(item, x), w);
            }
            try w.writeAll(" }");
        },
        .struct_literal => |fields| {
            try w.writeAll(".{ ");
            for (fields, 0..) |f, i| {
                if (i > 0) try w.writeAll(", ");
                try w.print(".{s} = {f}", .{ f.name, fmt_shown(sub(f.value, x)) });
            }
            try w.writeAll(" }");
        },
        .other => try w.writeAll("..."),
    }
}

// A binary operation inside another is written in parentheses
fn write_operand(x: Shown, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (x.e == .binary) {
        try w.writeAll("(");
        try write_expr(x, w);
        return w.writeAll(")");
    }
    try write_expr(x, w);
}

fn fmt_shown(x: Shown) std.fmt.Alt(Shown, write_expr) {
    return .{ .data = x };
}

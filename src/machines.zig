const std = @import("std");
const syntax = @import("syntax.zig");
const effects = @import("effects.zig");
const Diagnostic = @import("checker.zig").Diagnostic;

const Allocator = std.mem.Allocator;
const Effect = syntax.Effect;
const Expr = syntax.Expr;
const FnDecl = syntax.FnDecl;
const Machine = syntax.Machine;
const Stmt = syntax.Stmt;
const StructDecl = syntax.StructDecl;
const Value = effects.Value;

pub fn check(
    arena: Allocator,
    structs: []const StructDecl,
    machines: []const Machine,
    fns: []const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
) Allocator.Error!void {
    var s: System = .{ .arena = arena, .fns = fns, .diagnostics = diagnostics };
    for (machines) |*m| {
        s.where = try s.print("states {s}", .{m.name});
        try s.machines.put(arena, m.name, try s.read_machine(m));
    }
    for (fns) |f| if (f.defines()) |name| try s.effect_names.put(arena, name, {});
    for (fns) |*f| if (f.transition()) |t| {
        s.where = try s.print("fn {s}", .{f.name});
        try s.read_transition(f, t);
    };
    for (structs) |st| {
        s.where = try s.print("struct {s}", .{st.name});
        for (st.fields) |field| try s.only_on_values(field.effects);
    }
    for (fns) |*f| {
        s.where = try s.print("fn {s}", .{f.name});
        s.self = f;
        try s.only_on_values(f.returns);
        if (f.compile_time()) continue;
        var tracked: std.ArrayList(Tracked) = .empty;
        for (f.params) |p| try s.track(&tracked, p.name, p.effects, false);
        for (f.locals) |local| try s.track(&tracked, local.name, local.effects, true);
        const body = f.body orelse continue;
        s.tracked_here = tracked.items;
        try s.check_calls(body);
        for (tracked.items) |t| try s.follow(t, body);
    }
}

const StateInfo = struct { name: []const u8, start: bool = false, end: bool = false, carries: []const []const u8 = &.{} };

const Info = struct {
    name: []const u8,
    states: []const StateInfo,
    transitions: std.ArrayList(Transition) = .empty,

    fn find(m: *const Info, name: []const u8) ?usize {
        for (m.states, 0..) |st, i| {
            if (eql(st.name, name)) return i;
        }
        return null;
    }

    fn start(m: *const Info) ?usize {
        for (m.states, 0..) |st, i| {
            if (st.start) return i;
        }
        return null;
    }

    fn has_end(m: *const Info) bool {
        for (m.states) |st| {
            if (st.end) return true;
        }
        return false;
    }
};

// `retrying<3>`: a state, with the values it carries
const State = struct {
    index: usize,
    values: []const Value = &.{},

    fn eql(a: State, b: State) bool {
        if (a.index != b.index or a.values.len != b.values.len) return false;
        for (a.values, b.values) |x, y| {
            if (!x.eql(y)) return false;
        }
        return true;
    }
};

// A value in a state as a transition writes it: known, a name it's given, or worked out from one
const Term = union(enum) { value: Value, name: []const u8, offset: Offset };
const Offset = struct { name: []const u8, by: i128 };
const Pattern = struct { index: usize, terms: []const Term };

const Transition = struct {
    definition: *const FnDecl,
    symbol: []const u8,
    type_name: ?[]const u8, // what the symbol is: a definition only applies to values of that type
    from: Pattern,
    to: Pattern,
};

// What a parameter is when the function is called, and must be when it succeeds. `from` null: `_`, any state.
const Wanted = struct { from: ?State, to: State, moves: bool };

// A parameter or local in a state
const Tracked = struct {
    name: []const u8,
    machine: *const Info,
    type_name: ?[]const u8,
    local: bool,
    wanted: Wanted = undefined, // a parameter's
    begins: State = undefined, // a local's
};

// A transition that can happen from some state, with what it requires for that state's values
const Option = struct { transition: *const Transition, ops: []const Expr, to: State };

// Where one path stands with a tracked value: its state, and how far it is through each `Option`
// of that state. `lost`: a parameter given a new value.
const Now = struct {
    status: enum { absent, known, lost },
    state: State = .{ .index = 0 },
    steps: []const u16 = &.{},

    fn eql(a: Now, b: Now) bool {
        return a.status == b.status and a.state.eql(b.state) and std.mem.eql(u16, a.steps, b.steps);
    }
};

const Paths = []const Now;

const LoopExits = struct { breaks: std.ArrayList(Now) = .empty, continues: std.ArrayList(Now) = .empty };

// How many passes through a loop are followed before it's given up on: a loop that counts a state's
// value up or down could go on for as many passes as the value has
const max_passes = 64;

const System = struct {
    arena: Allocator,
    fns: []const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
    machines: std.StringArrayHashMapUnmanaged(Info) = .empty,
    effect_names: std.StringHashMapUnmanaged(void) = .empty,
    where: []const u8 = "",
    place: ?syntax.Place = null,
    quiet: bool = false, // reading a callee's signature, whose own check reports what's wrong with it
    self: *const FnDecl = undefined,
    tracked_here: []const Tracked = &.{},
    // While a function is checked against one tracked value
    tracked: Tracked = undefined,
    options_of: std.StringHashMapUnmanaged([]const Option) = .empty,
    loops: std.ArrayList(LoopExits) = .empty,
    before: Paths = &.{}, // before the expression being worked out, where a call in it that fails leaves things

    fn print(s: *System, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(s.arena, fmt, args);
    }

    fn report(s: *System, message: []const u8, help: ?[]const u8) Allocator.Error!void {
        if (s.quiet) return;
        for (s.diagnostics.items) |d| {
            if (eql(d.where, s.where) and eql(d.message, message)) return;
        }
        try s.diagnostics.append(s.arena, .{
            .where = s.where,
            .place = s.place,
            .message = message,
            .help = help,
        });
    }

    fn only_on_values(s: *System, list: []const Effect) Allocator.Error!void {
        for (list) |e| if (s.machines.contains(e.name)) {
            try s.report(try s.print("`{s}` can only be put on parameters and locals for now", .{e.name}), null);
        };
    }

    fn find_fn(s: *System, name: []const u8) ?*const FnDecl {
        for (s.fns) |*f| {
            if (eql(f.name, name)) return f;
        }
        return null;
    }

    fn read_machine(s: *System, m: *const Machine) Allocator.Error!Info {
        if (m.states.len == 0) try s.report(try s.print("`{s}` has no states", .{m.name}), null);
        var states: std.ArrayList(StateInfo) = .empty;
        var starts: usize = 0;
        for (m.states, 0..) |st, i| {
            for (m.states[0..i]) |earlier| if (eql(earlier.name, st.name)) {
                try s.report(try s.print("`{s}` has the state `{s}` twice", .{ m.name, st.name }), null);
            };
            var info: StateInfo = .{ .name = st.name };
            var carries: std.ArrayList([]const u8) = .empty;
            for (st.effects) |e| {
                if (e.args.len == 0 and eql(e.name, "start")) {
                    info.start = true;
                    starts += 1;
                } else if (e.args.len == 0 and eql(e.name, "end")) {
                    info.end = true;
                } else if (e.args.len == 0 and is_value_type(e.name)) {
                    try carries.append(s.arena, e.name);
                } else try s.report(
                    try s.print("`{f}` on `{s}` isn't `start`, `end`, or the type of a value it carries", .{ effects.fmt_effect(e), st.name }),
                    "a state can carry integers and `bool`s, which are known at compile time",
                );
            }
            if (info.start and carries.items.len > 0) try s.report(
                try s.print("`{s}` is where a value starts, so it can't carry values: nothing would give them", .{st.name}),
                null,
            );
            info.carries = carries.items;
            try states.append(s.arena, info);
        }
        if (starts > 1) try s.report(try s.print("`{s}` has more than one `start` state", .{m.name}), "a value starts in one state");
        return .{ .name = m.name, .states = states.items };
    }

    fn read_transition(s: *System, f: *const FnDecl, t: Effect) Allocator.Error!void {
        const m = s.machines.getPtr(t.name) orelse return s.report(
            try s.print("`{f}` takes a value from one state to another, but `{s}` isn't declared with `states`", .{ effects.fmt_effect(t), t.name }),
            null,
        );
        // What a state means is the business of the file that declares it, as a field's is when it isn't `pub`
        const home = if (std.mem.lastIndexOfScalar(u8, m.name, '.')) |dot| m.name[0..dot] else "";
        if (!eql(home, f.module)) return s.report(
            try s.print("`{s}` defines a `{s}` transition, but only the file that declares `{s}` can", .{ f.name, m.name, m.name }),
            null,
        );
        const reported = s.diagnostics.items.len;
        var transitions: usize = 0;
        for (f.effects) |e| if (e.args.len == 1 and is_transition(e.args[0])) {
            transitions += 1;
        };
        if (transitions > 1) try s.report(try s.print("`{s}` defines more than one transition", .{f.name}), "a function defines one");
        var symbols: usize = 0;
        for (f.params) |p| {
            if (effects.symbol_of(p.effects) != null) {
                symbols += 1;
            } else if (!effects.is_compile_time(p.effects)) try s.report(
                try s.print("`{s}` is a value the transition is given, so it must be an integer or a `bool`", .{p.name}),
                null,
            );
        }
        if (symbols != 1) return s.report(
            try s.print(
                "`{s}` defines a `{s}` transition, so it needs one `symbol<...>` parameter: the value that goes through it",
                .{ f.name, m.name },
            ),
            null,
        );
        const symbol = effects.symbol_of(f.params[0].effects) orelse return s.report(
            try s.print("`{s}`'s `symbol<...>` parameter comes first, before the values it's given", .{f.name}),
            null,
        );
        for (f.returns) |e| if (!eql(e.name, "void")) {
            try s.report(try s.print("`{s}` defines a `{s}` transition, so it returns nothing", .{ f.name, m.name }), null);
        };
        if (f.body) |body| if (effects.loops(body)) try s.report(
            try s.print("`{s}` loops, but what a transition requires must be worked out at compile time", .{f.name}),
            null,
        );
        const sides = split_transition(t.args[0]).?;
        const from = try s.pattern(m, sides.from, f, false) orelse return;
        const to = try s.pattern(m, sides.to, f, true) orelse return;
        // A transition's values are given by matching the state it starts from
        for (f.params[1..]) |p| if (!names_term(from.terms, p.name)) try s.report(
            try s.print("`{s}` must be named in `{s}`, the state `{s}` starts from, since that's how it's given", .{ p.name, sides.from, f.name }),
            null,
        );
        if (s.diagnostics.items.len > reported) return;
        try m.transitions.append(s.arena, .{
            .definition = f,
            .symbol = f.params[0].name,
            .type_name = if (symbol.args.len == 1) strip(symbol.args[0]) else null,
            .from = from,
            .to = to,
        });
    }

    // `retrying<n - 1>` in `definition`, or a state given in a signature (`definition` null), whose
    // values must be known
    fn pattern(s: *System, m: *const Info, written: []const u8, definition: ?*const FnDecl, worked_out: bool) Allocator.Error!?Pattern {
        const st = try split_state(s.arena, written);
        const index = m.find(st.name) orelse {
            try s.report(
                try s.print("`{s}` has no state `{s}`", .{ m.name, st.name }),
                try s.print("its states are {s}", .{try s.listed(m, false)}),
            );
            return null;
        };
        const carries = m.states[index].carries;
        if (st.values.len != carries.len) {
            try s.report(
                if (carries.len == 0)
                    try s.print("`{s}` carries no values, so it's written `{s}`", .{ st.name, st.name })
                else
                    try s.print(
                        "`{s}` carries {d} value{s}, so it's written like `{s}`",
                        .{ st.name, carries.len, plural(carries.len), try s.example(m.states[index]) },
                    ),
                null,
            );
            return null;
        }
        const terms = try s.arena.alloc(Term, carries.len);
        for (st.values, carries, terms) |v, ty, *term| {
            if (effects.parse_value(v)) |value| {
                if (!fits(ty, value)) {
                    try s.report(try s.print("`{f}` isn't a `{s}`, which `{s}` carries", .{ effects.fmt_value(value), ty, st.name }), null);
                    return null;
                }
                term.* = .{ .value = value };
                continue;
            }
            const d = definition orelse {
                try s.report(
                    try s.print("`{s}` in `{s}` isn't known at compile time", .{ v, written }),
                    "a state's values are written as integers, `true` or `false`",
                );
                return null;
            };
            const offset = parse_offset(v);
            const name = if (offset) |o| o.name else v;
            if (!is_value_param(d, name)) {
                try s.report(try s.print("`{s}` in `{s}` isn't one of the values `{s}` is given", .{ name, written, d.name }), null);
                return null;
            }
            if (offset != null and !worked_out) {
                try s.report(
                    try s.print(
                        "`{s}` is matched against the state a value is in, so `{s}` must be a name or a value, not worked out",
                        .{ written, v },
                    ),
                    try s.print("match a name, like `{s}<{s}>`, and work out `{s}` in the state it goes to", .{ st.name, name, v }),
                );
                return null;
            }
            term.* = if (offset) |o| .{ .offset = o } else .{ .name = name };
        }
        return .{ .index = index, .terms = terms };
    }

    fn state(s: *System, m: *const Info, written: []const u8) Allocator.Error!?State {
        const p = try s.pattern(m, written, null, false) orelse return null;
        const values = try s.arena.alloc(Value, p.terms.len);
        for (p.terms, values) |term, *v| v.* = term.value;
        return .{ .index = p.index, .values = values };
    }

    // What a parameter's `Lock<a -> b>` or `Lock<a>` wants
    fn wanted(s: *System, name: []const u8, m: *const Info, e: Effect) Allocator.Error!?Wanted {
        if (e.args.len == 0) {
            try s.report(
                try s.print("`{s}` is `{s}`, but which state it's in must be said", .{ name, m.name }),
                try s.print("write it like `{s}<{s}>`", .{ m.name, try s.example(m.states[0]) }),
            );
            return null;
        }
        if (e.args.len > 1) {
            try s.report(
                try s.print("`{f}` gives more than one state", .{effects.fmt_effect(e)}),
                try s.print("write one state, or a transition like `{s}<a -> b>`", .{m.name}),
            );
            return null;
        }
        const sides = split_transition(e.args[0]) orelse {
            if (eql(e.args[0], "_")) {
                try s.report(
                    try s.print("`_` stands for any state, so `{s}` must say which one it ends in", .{name}),
                    try s.print("write it like `{s}<_ -> {s}>`", .{ m.name, try s.example(m.states[0]) }),
                );
                return null;
            }
            const st = try s.state(m, e.args[0]) orelse return null;
            return .{ .from = st, .to = st, .moves = false };
        };
        const to = try s.state(m, sides.to) orelse return null;
        if (!eql(sides.from, "_")) return .{ .from = try s.state(m, sides.from) orelse return null, .to = to, .moves = true };
        // Each state is followed from, so none can carry values
        for (m.states) |st| if (st.carries.len > 0) {
            try s.report(try s.print(
                "`_` stands for any state of `{s}`, but `{s}` carries values, so not every state can be followed",
                .{ m.name, st.name },
            ), null);
            return null;
        };
        return .{ .from = null, .to = to, .moves = true };
    }

    // `unlocked`, or `_` for any state
    fn shown_from(s: *System, m: *const Info, from: ?State) Allocator.Error![]const u8 {
        return if (from) |st| s.shown(m, st) else "_";
    }

    fn track(s: *System, out: *std.ArrayList(Tracked), name: []const u8, list: []const Effect, local: bool) Allocator.Error!void {
        for (list, 0..) |e, i| {
            const m = s.machines.getPtr(e.name) orelse continue;
            if (has(list[0..i], m.name)) {
                try s.report(try s.print("`{s}` is given two `{s}` states", .{ name, m.name }), null);
                return;
            }
            var t: Tracked = .{ .name = name, .machine = m, .type_name = s.type_of(list), .local = local };
            if (!local) {
                t.wanted = try s.wanted(name, m, e) orelse continue;
                if (t.wanted.moves and !has(list, "refmut")) {
                    try s.report(
                        try s.print("`{s}` goes from `{s}` to `{s}`, which only a value borrowed with `&mut` can do", .{
                            name,
                            try s.shown_from(m, t.wanted.from),
                            try s.shown(m, t.wanted.to),
                        }),
                        "the caller sees the value change only through a `&mut`",
                    );
                    continue;
                }
            } else if (e.args.len == 0) {
                t.begins = .{ .index = m.start() orelse {
                    try s.report(
                        try s.print("`{s}` has no `start` state, so `{s}` must say which state it begins in", .{ m.name, name }),
                        try s.print("write it like `{s}<{s}>`", .{ m.name, try s.example(m.states[0]) }),
                    );
                    continue;
                } };
            } else if (e.args.len == 1 and split_transition(e.args[0]) != null) {
                try s.report(
                    try s.print("a local begins in one state, so `{s}` can't be `{f}`", .{ name, effects.fmt_effect(e) }),
                    try s.print("write the state it begins in, like `{s}<{s}>`", .{ m.name, split_transition(e.args[0]).?.from }),
                );
                continue;
            } else {
                const w = try s.wanted(name, m, e) orelse continue;
                t.begins = w.from.?;
            }
            try out.append(s.arena, t);
        }
    }

    // What a value is, for telling which transitions apply to it: `&mut Mutex` and `~Mutex` are `Mutex`
    fn type_of(s: *System, list: []const Effect) ?[]const u8 {
        for (list) |e| {
            const wraps = eql(e.name, "ref") or eql(e.name, "refmut") or eql(e.name, "own") or eql(e.name, "static");
            if (wraps and e.args.len == 1) return strip(e.args[0]);
        }
        for (list) |e| {
            if (e.args.len > 0 or s.machines.contains(e.name) or s.effect_names.contains(e.name)) continue;
            if (eql(e.name, "nullable") or eql(e.name, "keeps") or eql(e.name, "frees") or eql(e.name, "moves")) continue;
            return e.name;
        }
        return null;
    }

    // A definition only exists at compile time, and a value a parameter needs in a state must be one
    // whose state is known
    fn check_calls(s: *System, stmts: []const Stmt) Allocator.Error!void {
        const place = s.place;
        defer s.place = place;
        for (stmts) |stmt| switch (stmt) {
            .at => |p| s.place = p,
            .evaluate => |e| {
                var parts: std.ArrayList(Expr) = .empty;
                try effects.collect(s.arena, &parts, e.value);
                for (parts.items) |part| if (part == .call) try s.check_call(part.call);
            },
            .if_else => |b| {
                try s.check_calls(b.then_body);
                try s.check_calls(b.else_body);
            },
            .loop => |l| {
                try s.check_calls(l.condition);
                try s.check_calls(l.body);
            },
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

    fn check_call(s: *System, call: Expr.Called) Allocator.Error!void {
        const func = call.func orelse return;
        const callee = s.find_fn(func) orelse return;
        if (callee.transition()) |t| return s.report(
            try s.print("`{s}` defines a `{s}` transition, so it only exists at compile time and can't be called", .{ func, t.name }),
            null,
        );
        var given = arguments(call);
        while (given.next()) |arg| {
            if (arg.index >= callee.params.len) break;
            for (callee.params[arg.index].effects) |e| {
                const m = s.machines.getPtr(e.name) orelse continue;
                if (s.is_tracked(arg.value, m)) continue;
                const from = if (e.args.len == 1) if (split_transition(e.args[0])) |sides| sides.from else e.args[0] else "_";
                const needs = if (eql(from, "_")) m.name else try s.print("{s}<{s}>", .{ m.name, from });
                if (named(arg.value)) |name| {
                    try s.report(
                        try s.print("`{s}` needs `{s}` to be `{s}`, but nothing says what state `{s}` is in", .{ func, name, needs, name }),
                        try s.print("say it where `{s}` is declared, like `{s}: [..., {s}]`", .{ name, name, needs }),
                    );
                } else try s.report(
                    try s.print("`{s}` needs its argument to be `{s}`, which only a parameter or local can say for now", .{ func, needs }),
                    null,
                );
            }
        }
    }

    fn is_tracked(s: *System, e: Expr, m: *const Info) bool {
        for (s.tracked_here) |t| {
            if (t.machine == m and effects.names(e, t.name)) return true;
        }
        return false;
    }

    fn follow(s: *System, t: Tracked, body: []const Stmt) Allocator.Error!void {
        s.tracked = t;
        s.options_of = .empty;
        var starts: std.ArrayList(Now) = .empty;
        if (t.local) {
            try starts.append(s.arena, .{ .status = .absent });
        } else if (t.wanted.from) |from| {
            try starts.append(s.arena, try s.at(from));
        } else for (0..t.machine.states.len) |i| try starts.append(s.arena, try s.at(.{ .index = i }));
        const end = try s.walk(body, starts.items);
        s.place = s.self.declared(t.name);
        defer s.place = null;
        try s.returning(end, true);
    }

    fn at(s: *System, st: State) Allocator.Error!Now {
        const steps = try s.arena.alloc(u16, (try s.options(st)).len);
        @memset(steps, 0);
        return .{ .status = .known, .state = st, .steps = steps };
    }

    // The transitions of the tracked value's type that can happen from `st`, worked out for its values
    fn options(s: *System, st: State) Allocator.Error![]const Option {
        const t = s.tracked;
        const key = try s.shown(t.machine, st);
        if (s.options_of.get(key)) |known| return known;
        var out: std.ArrayList(Option) = .empty;
        for (t.machine.transitions.items) |*tr| {
            if (tr.from.index != st.index) continue;
            if (t.type_name) |mine| if (tr.type_name) |theirs| if (!eql(mine, theirs)) continue;
            var run: effects.Run = .{ .arena = s.arena, .symbol = tr.symbol };
            if (!try bind(s.arena, &run.env, tr.from.terms, st.values)) continue;
            _ = try run.stmts(tr.definition.body orelse &.{});
            if (run.failed) |why| {
                try s.report(try s.print("`{s}` can't be worked out from `{s}`: {s}", .{ key, tr.definition.name, why }), null);
                continue;
            }
            if (run.ops.items.len == 0) {
                const where, const place = .{ s.where, s.place };
                s.place = null;
                s.where = try s.print("fn {s}", .{tr.definition.name});
                try s.report(
                    try s.print(
                        "`{s}` does nothing to `{s}` from `{s}`, so it can't be told when it happens",
                        .{ tr.definition.name, tr.symbol, key },
                    ),
                    null,
                );
                s.where = where;
                s.place = place;
                continue;
            }
            const to = try target(s.arena, t.machine, tr.to, &run.env) orelse continue;
            try out.append(s.arena, .{ .transition = tr, .ops = run.ops.items, .to = to });
        }
        try s.options_of.put(s.arena, key, out.items);
        return out.items;
    }

    fn walk(s: *System, stmts: []const Stmt, start: Paths) Allocator.Error!Paths {
        const place = s.place;
        defer s.place = place;
        const t = s.tracked;
        var paths = start;
        for (stmts) |stmt| {
            if (paths.len == 0) break;
            switch (stmt) {
                .at => |p| s.place = p,
                .evaluate => |e| {
                    s.before = paths;
                    var next: std.ArrayList(Now) = .empty;
                    for (paths) |p| try add(s.arena, &next, try s.evaluate(p, e));
                    paths = next.items;
                },
                // Declared again, in the next pass of a loop or another block, so the old one went out of scope
                .undefined => |x| if (eql(x, t.name)) {
                    var next: std.ArrayList(Now) = .empty;
                    for (paths) |p| {
                        if (p.status == .known) try s.unended(p.state, "can go out of scope while");
                        try add(s.arena, &next, .{ .status = .absent });
                    }
                    paths = next.items;
                },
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
                .call => |c| paths = try s.after_call(c, paths),
                .let_call => |c| paths = try s.after_call(c.call, paths),
                .ret, .ret_value, .ret_computed => {
                    try s.returning(paths, true);
                    paths = &.{};
                },
                .ret_error, .ret_caught => {
                    try s.returning(paths, false);
                    paths = &.{};
                },
                else => {},
            }
        }
        return paths;
    }

    // A call that fails has done nothing, so its handler, or the caller it fails to, sees what was
    // there before the expression it's in
    fn after_call(s: *System, c: syntax.Call, paths: Paths) Allocator.Error!Paths {
        const before = s.before;
        switch (c.on_error) {
            .cannot_fail => return paths,
            .propagate => {
                try s.returning(before, false);
                return paths;
            },
            .replace => return merge(s.arena, paths, before),
            .handle => |body| return merge(s.arena, paths, try s.walk(body, before)),
            .cases => |cases| {
                var out = paths;
                for (cases) |case| out = try merge(s.arena, out, try s.walk(case.body, before));
                return out;
            },
        }
    }

    // A pass may or may not run, so the paths at the top are those before it and after every pass,
    // until they stop changing
    fn loop(s: *System, l: Stmt.Loop, before: Paths) Allocator.Error!Paths {
        try s.loops.append(s.arena, .{});
        defer _ = s.loops.pop();
        var top = before;
        var exits: Paths = &.{};
        var passes: usize = 0;
        while (true) : (passes += 1) {
            const tested = try s.walk(l.condition, top);
            exits = try merge(s.arena, exits, tested);
            const after = try s.walk(l.body, tested);
            const next = try merge(s.arena, try merge(s.arena, top, after), s.loops.items[s.loops.items.len - 1].continues.items);
            if (next.len == top.len) break;
            if (passes == max_passes) {
                try s.report(try s.print("`{s}` can be in too many states in this loop to follow", .{s.tracked.name}), null);
                break;
            }
            top = next;
        }
        return merge(s.arena, exits, s.loops.items[s.loops.items.len - 1].breaks.items);
    }

    fn unended(s: *System, st: State, how: []const u8) Allocator.Error!void {
        const m = s.tracked.machine;
        if (!m.has_end() or m.states[st.index].end) return;
        var way = try s.calling_to(st, null);
        if (way == null) for (try s.options(st)) |o| if (m.states[o.to.index].end) {
            way = try s.doing(o);
            break;
        };
        try s.report(
            try s.print(
                "`{s}` {s} `{s}`, but `{s}` only ends in {s}",
                .{ s.tracked.name, how, try s.shown(m, st), m.name, try s.listed(m, true) },
            ),
            way,
        );
    }

    // `succeeded`: a return, rather than an error going back to the caller, which sees its own values
    // as they were before the call
    fn returning(s: *System, paths: Paths, succeeded: bool) Allocator.Error!void {
        const t = s.tracked;
        for (paths) |p| {
            if (p.status != .known) continue;
            if (t.local) {
                try s.unended(p.state, "can go out of scope while");
                continue;
            }
            if (!succeeded or p.state.eql(t.wanted.to)) continue;
            const m = t.machine;
            const now = try s.shown(m, p.state);
            const message = if (!t.wanted.moves)
                try s.print(
                    "`{s}` says `{s}` is `{s}`, but it can return while it's `{s}`",
                    .{ s.self.name, t.name, try s.shown(m, t.wanted.to), now },
                )
            else if (t.wanted.from != null and p.state.eql(t.wanted.from.?))
                try s.print("`{s}` says `{s}` goes from `{s}` to `{s}`, but it can return with `{s}` still `{s}`", .{
                    s.self.name, t.name, now, try s.shown(m, t.wanted.to), t.name, now,
                })
            else
                try s.print("`{s}` says `{s}` goes from `{s}` to `{s}`, but it can return while it's `{s}`", .{
                    s.self.name, t.name, try s.shown_from(m, t.wanted.from), try s.shown(m, t.wanted.to), now,
                });
            var way = try s.calling_to(p.state, t.wanted.to);
            if (way == null) for (try s.options(p.state)) |o| if (o.to.eql(t.wanted.to)) {
                way = try s.doing(o);
                break;
            };
            try s.report(message, way);
        }
    }

    // A function that takes the tracked value from `from` to `to`, or to an end state when `to` is null:
    // what to call, rather than the operations a transition is defined by
    fn calling_to(s: *System, from: State, to: ?State) Allocator.Error!?[]const u8 {
        const t = s.tracked;
        for (s.fns) |*f| {
            if (f.compile_time() or f == s.self) continue;
            for (f.params) |p| for (p.effects) |e| {
                if (!eql(e.name, t.machine.name)) continue;
                if (t.type_name) |mine| if (s.type_of(p.effects)) |theirs| if (!eql(mine, theirs)) continue;
                s.quiet = true;
                const w = try s.wanted(p.name, t.machine, e);
                s.quiet = false;
                const want = w orelse continue;
                if (!want.moves) continue;
                if (want.from) |needs| if (!needs.eql(from)) continue;
                const reaches = if (to) |st| want.to.eql(st) else t.machine.states[want.to.index].end;
                if (reaches) return try s.print("call `{s}`, which takes it to `{s}`", .{ f.name, try s.shown(t.machine, want.to) });
            };
        }
        return null;
    }

    fn doing(s: *System, o: Option) Allocator.Error![]const u8 {
        var ops: std.ArrayList(u8) = .empty;
        for (o.ops, 0..) |op, i| {
            if (i > 0) try ops.appendSlice(s.arena, ", then ");
            try ops.appendSlice(
                s.arena,
                try s.print("`{f}`", .{effects.fmt_expr(op, o.transition.symbol, s.tracked.name)}),
            );
        }
        return s.print("do {s}, as `{s}` defines it", .{ ops.items, o.transition.definition.name });
    }

    fn evaluate(s: *System, p: Now, e: Stmt.Evaluated) Allocator.Error!Now {
        const t = s.tracked;
        var now = p;
        if (now.status == .known) {
            var run: effects.Run = .{ .arena = s.arena, .symbol = "" };
            const done = try effects.worked_out(s.arena, e);
            const value = try run.fold(done) orelse done;
            var parts: std.ArrayList(Expr) = .empty;
            try effects.collect(s.arena, &parts, value);
            for (parts.items) |part| now = try s.step(now, part);
        }
        const into = e.into orelse return now;
        if (!eql(into, t.name)) return now;
        if (!t.local) {
            if (now.status == .known) try s.report(
                try s.print("`{s}` is given a new value, so what `{s}` state it's in isn't known any more", .{ t.name, t.machine.name }),
                null,
            );
            return .{ .status = .lost };
        }
        // Declared again, the old one went out of scope
        if (now.status == .known) try s.unended(now.state, if (e.declares) "can go out of scope while" else "is given a new value while");
        return s.at(t.begins);
    }

    // `part` is passed to a parameter that says what state it's in, or it's one more of what some
    // transitions from this state require
    fn step(s: *System, now: Now, part: Expr) Allocator.Error!Now {
        if (now.status != .known) return now;
        if (part == .call) if (try s.passed(now, part.call)) |after| return after;
        const t = s.tracked;
        const opts = try s.options(now.state);
        const steps = try s.arena.dupe(u16, now.steps);
        var done: ?Option = null;
        for (opts, steps) |o, *at_step| {
            if (effects.same(o.ops[at_step.*], part, o.transition.symbol, t.name)) at_step.* += 1;
            if (at_step.* < o.ops.len) continue;
            if (done) |d| {
                if (!d.to.eql(o.to)) try s.report(
                    try s.print("`{s}` and `{s}` both take `{s}` from `{s}` this way, so which state it's in can't be told", .{
                        d.transition.definition.name,
                        o.transition.definition.name,
                        t.name,
                        try s.shown(t.machine, now.state),
                    }),
                    null,
                );
                continue;
            }
            done = o;
        }
        if (done) |o| return s.at(o.to);
        return .{ .status = .known, .state = now.state, .steps = steps };
    }

    fn passed(s: *System, now: Now, call: Expr.Called) Allocator.Error!?Now {
        const t = s.tracked;
        const callee = s.find_fn(call.func orelse return null) orelse return null;
        var given = arguments(call);
        while (given.next()) |arg| {
            if (arg.index >= callee.params.len) break;
            if (!effects.names(arg.value, t.name)) continue;
            const param = callee.params[arg.index];
            for (param.effects) |e| {
                if (!eql(e.name, t.machine.name)) continue;
                s.quiet = true;
                const w = try s.wanted(param.name, t.machine, e);
                s.quiet = false;
                const needs = w orelse return now;
                if (needs.from != null and !now.state.eql(needs.from.?)) {
                    var way = try s.calling_to(now.state, needs.from.?);
                    if (way == null) for (try s.options(now.state)) |o| if (o.to.eql(needs.from.?)) {
                        way = try s.doing(o);
                        break;
                    };
                    try s.report(
                        try s.print("`{s}` needs `{s}` to be `{s}`, but it may be `{s}`", .{
                            callee.name,
                            t.name,
                            try s.shown(t.machine, needs.from.?),
                            try s.shown(t.machine, now.state),
                        }),
                        way,
                    );
                }
                // An owned value passed on is the callee's to end
                if (t.local and arg.value == .name and has(param.effects, "own")) return .{ .status = .absent };
                return try s.at(needs.to);
            }
        }
        return null;
    }

    fn shown(s: *System, m: *const Info, st: State) Allocator.Error![]const u8 {
        const name = m.states[st.index].name;
        if (st.values.len == 0) return name;
        var values: std.ArrayList(u8) = .empty;
        for (st.values, 0..) |v, i| {
            if (i > 0) try values.appendSlice(s.arena, ", ");
            try values.appendSlice(s.arena, try s.print("{f}", .{effects.fmt_value(v)}));
        }
        return s.print("{s}<{s}>", .{ name, values.items });
    }

    // `unlocked`, or `closed` or `failed`: a machine's end states, or with `and`, all of them
    fn listed(s: *System, m: *const Info, ends: bool) Allocator.Error![]const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (m.states) |st| if (!ends or st.end) try names.append(s.arena, try s.print("`{s}`", .{st.name}));
        if (names.items.len <= 1) return std.mem.join(s.arena, "", names.items);
        const last = names.items.len - 1;
        return s.print(
            "{s} {s} {s}",
            .{
                try std.mem.join(s.arena, ", ", names.items[0..last]),
                if (ends) "or" else "and",
                names.items[last],
            },
        );
    }

    // `retrying<0>`
    fn example(s: *System, st: StateInfo) Allocator.Error![]const u8 {
        if (st.carries.len == 0) return st.name;
        var values: std.ArrayList([]const u8) = .empty;
        for (st.carries) |ty| try values.append(s.arena, if (eql(ty, "bool")) "true" else "0");
        return s.print("{s}<{s}>", .{ st.name, try std.mem.join(s.arena, ", ", values.items) });
    }
};

// A call's arguments with the parameter each goes to: `m.lock()` passes `m` to the first
const Arguments = struct {
    call: Expr.Called,
    i: usize = 0,

    const Given = struct { value: Expr, index: usize };

    fn next(a: *Arguments) ?Given {
        const skip: usize = if (a.call.receiver != null) 1 else 0;
        defer a.i += 1;
        if (skip == 1 and a.i == 0) return .{ .value = a.call.receiver.?.*, .index = 0 };
        const at = a.i - skip;
        if (at >= a.call.args.len) return null;
        return .{ .value = a.call.args[at], .index = a.i };
    }
};

fn arguments(call: Expr.Called) Arguments {
    return .{ .call = call };
}

// Gives each name in `terms` the value it matches. False when `values` aren't of the pattern.
fn bind(arena: Allocator, env: *std.StringHashMapUnmanaged(Value), terms: []const Term, values: []const Value) Allocator.Error!bool {
    for (terms, values) |term, v| switch (term) {
        .value => |x| if (!x.eql(v)) return false,
        .name => |n| {
            if (env.get(n)) |bound| if (!bound.eql(v)) return false;
            try env.put(arena, n, v);
        },
        .offset => return false,
    };
    return true;
}

// The state a transition goes to, with its values worked out. Null when one doesn't fit, so the
// transition can't happen from here: `retrying<n - 1>` from `retrying<0>`.
fn target(arena: Allocator, m: *const Info, p: Pattern, env: *const std.StringHashMapUnmanaged(Value)) Allocator.Error!?State {
    const values = try arena.alloc(Value, p.terms.len);
    for (p.terms, values, m.states[p.index].carries) |term, *v, ty| {
        v.* = switch (term) {
            .value => |x| x,
            .name => |n| env.get(n).?,
            .offset => |o| blk: {
                const base = env.get(o.name).?;
                if (base != .int) return null;
                const sum = @addWithOverflow(base.int, o.by);
                if (sum[1] != 0) return null;
                break :blk .{ .int = sum[0] };
            },
        };
        if (!fits(ty, v.*)) return null;
    }
    return .{ .index = p.index, .values = values };
}

fn fits(ty: []const u8, v: Value) bool {
    if (eql(ty, "bool")) return v == .boolean;
    const int = syntax.int_types.get(ty) orelse return false;
    return v == .int and v.int >= int.min() and v.int <= int.max();
}

fn is_value_type(name: []const u8) bool {
    return syntax.int_types.has(name) or eql(name, "bool");
}

fn is_value_param(f: *const FnDecl, name: []const u8) bool {
    for (f.params[1..]) |p| {
        if (eql(p.name, name)) return true;
    }
    return false;
}

fn names_term(terms: []const Term, name: []const u8) bool {
    for (terms) |term| {
        if (term == .name and eql(term.name, name)) return true;
    }
    return false;
}

fn add(arena: Allocator, list: *std.ArrayList(Now), p: Now) Allocator.Error!void {
    for (list.items) |q| {
        if (q.eql(p)) return;
    }
    try list.append(arena, p);
}

fn merge(arena: Allocator, a: Paths, b: Paths) Allocator.Error!Paths {
    var out: std.ArrayList(Now) = .empty;
    for (a) |p| try add(arena, &out, p);
    for (b) |p| try add(arena, &out, p);
    return out.items;
}

fn named(e: Expr) ?[]const u8 {
    return switch (e) {
        .name => |n| n,
        .borrow => |b| named(b.value),
        else => null,
    };
}

fn has(list: []const Effect, name: []const u8) bool {
    for (list) |e| {
        if (eql(e.name, name)) return true;
    }
    return false;
}

// `&mut Mutex` is a `Mutex`
fn strip(written: []const u8) []const u8 {
    var rest = written;
    while (true) {
        const before = rest.len;
        rest = std.mem.trimStart(u8, rest, "&~* ");
        if (std.mem.startsWith(u8, rest, "mut ")) rest = rest["mut ".len..];
        if (rest.len == before) return rest;
    }
}

fn is_transition(written: []const u8) bool {
    return std.mem.indexOf(u8, written, " -> ") != null;
}

const Sides = struct { from: []const u8, to: []const u8 };

// Lowering writes a transition as `a -> b`, and a state as `name` or `name<v, w>`
fn split_transition(written: []const u8) ?Sides {
    const arrow = std.mem.indexOf(u8, written, " -> ") orelse return null;
    return .{ .from = written[0..arrow], .to = written[arrow + " -> ".len ..] };
}

const Split = struct { name: []const u8, values: []const []const u8 };

fn split_state(arena: Allocator, written: []const u8) Allocator.Error!Split {
    const open = std.mem.indexOfScalar(u8, written, '<') orelse return .{ .name = written, .values = &.{} };
    var values: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitSequence(u8, written[open + 1 .. written.len - 1], ", ");
    while (it.next()) |v| try values.append(arena, v);
    return .{ .name = written[0..open], .values = values.items };
}

// `n - 1`
fn parse_offset(written: []const u8) ?Offset {
    var it = std.mem.splitScalar(u8, written, ' ');
    const name = it.next() orelse return null;
    const op = it.next() orelse return null;
    const amount = effects.parse_value(it.next() orelse return null) orelse return null;
    if (amount != .int) return null;
    if (eql(op, "+")) return .{ .name = name, .by = amount.int };
    if (eql(op, "-")) return .{ .name = name, .by = -amount.int };
    return null;
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

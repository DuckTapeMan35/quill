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
    var s: System = .{ .arena = arena, .structs = structs, .fns = fns, .diagnostics = diagnostics };
    for (structs) |st| for (st.fields) |field| if (s.annotation(field.effects)) |a| {
        s.where = try s.print("struct {s}", .{st.name});
        try s.report(
            try s.print("`{s}` says which variant of `{s}` it holds, which a field can't yet", .{ field.name, a.union_decl.name }),
            null,
        );
    };
    for (fns) |*f| {
        s.where = try s.print("fn {s}", .{f.name});
        s.self = f;
        s.ceilings = .empty;
        s.returned = try s.one_variant("the return value", f.returns, "a return value is one variant, like `-> Shape<circle>`");
        var start: Masks = .empty;
        for (f.locals) |local| if (try s.one_variant(
            try s.print("`{s}`", .{local.name}),
            local.effects,
            "a local is one variant wherever it's given a value, like `s: Shape<circle>`",
        )) |v| {
            try s.ceilings.put(arena, local.name, v);
        };
        for (f.params) |p| {
            const w = try s.wanted(p.name, p.effects) orelse continue;
            const from = w.from orelse continue;
            try start.put(arena, p.name, from);
            if (!refers_mutably(p.effects)) try s.ceilings.put(arena, p.name, from);
        }
        if (f.compile_time()) continue;
        const body = f.body orelse continue;
        if (try s.walk(body, start)) |end| try s.returning(end);
    }
}

// Which variants each tracked value may be, by where it's held: `s`, `a.shape`. One that isn't here
// may be any.
const Masks = std.StringArrayHashMapUnmanaged(u64);

// What a parameter says: the variants it may be when called (null: any), and when it succeeds
const Wanted = struct { union_decl: StructDecl, from: ?u64, to: ?u64, moves: bool };

// `Shape<circle>` as written
const Annotation = struct { union_decl: StructDecl, text: []const u8, count: usize };

const LoopExits = struct { breaks: ?Masks = null, continues: ?Masks = null };

const System = struct {
    arena: Allocator,
    structs: []const StructDecl,
    fns: []const FnDecl,
    diagnostics: *std.ArrayList(Diagnostic),
    where: []const u8 = "",
    place: ?syntax.Place = null, // the statement being checked
    self: *const FnDecl = undefined,
    quiet: bool = false, // reading a callee's signature, whose own check reports what's wrong with it
    loops: std.ArrayList(LoopExits) = .empty,
    ceilings: Masks = .empty, // the one variant each name declared with one always is
    returned: ?u64 = null, // the variant the function says it returns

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

    fn find_struct(s: *System, name: []const u8) ?StructDecl {
        for (s.structs) |st| {
            if (eql(st.name, name)) return st;
        }
        return null;
    }

    fn find_fn(s: *System, name: []const u8) ?*const FnDecl {
        for (s.fns) |*f| {
            if (eql(f.name, name)) return f;
        }
        return null;
    }

    fn tagged(s: *System, name: []const u8) ?StructDecl {
        const st = s.find_struct(name) orelse return null;
        return if (st.kind == .tagged_union) st else null;
    }

    fn annotation(s: *System, list: []const Effect) ?Annotation {
        for (list) |e| {
            if (e.args.len == 0) continue;
            const st = s.tagged(e.name) orelse continue;
            return .{ .union_decl = st, .text = e.args[0], .count = e.args.len };
        }
        return null;
    }

    // A local's or a return value's variant, which doesn't change
    fn one_variant(s: *System, what: []const u8, list: []const Effect, help: []const u8) Allocator.Error!?u64 {
        const a = s.annotation(list) orelse return null;
        if (refers_mutably(list) or has(list, "ref")) {
            try s.report(try s.print("{s} is a reference, which can't say which variant it points at yet", .{what}), null);
            return null;
        }
        if (a.count > 1 or std.mem.indexOf(u8, a.text, " -> ") != null or eql(a.text, "_")) {
            try s.report(try s.print("{s} says `{s}<{s}>`, but it's always one variant", .{ what, a.union_decl.name, a.text }), help);
            return null;
        }
        return try s.variant(a.union_decl, a.text);
    }

    // What a function says it returns, read where it's called
    fn returns_of(s: *System, callee: *const FnDecl, st: StructDecl) ?u64 {
        const a = s.annotation(callee.returns) orelse return null;
        if (!eql(a.union_decl.name, st.name) or a.count > 1) return null;
        const i = st.variant_index(a.text) orelse return null;
        return @as(u64, 1) << @intCast(i);
    }

    fn wanted(s: *System, name: []const u8, list: []const Effect) Allocator.Error!?Wanted {
        for (list) |e| {
            if (e.args.len == 0) continue;
            const st = s.tagged(e.name) orelse continue;
            if (e.args.len > 1) {
                try s.report(
                    try s.print("`{s}` says more than one variant of `{s}`", .{ name, st.name }),
                    "write one, or one it goes from and one it goes to, like `Shape<circle -> square>`",
                );
                return null;
            }
            const arrow = std.mem.indexOf(u8, e.args[0], " -> ");
            const from_text = if (arrow) |a| e.args[0][0..a] else e.args[0];
            const to_text = if (arrow) |a| e.args[0][a + " -> ".len ..] else e.args[0];
            if (arrow == null and eql(from_text, "_")) {
                try s.report(
                    try s.print("`_` stands for any variant, so `{s}` must say which one it ends as", .{name}),
                    "write it like `Shape<_ -> circle>`",
                );
                return null;
            }
            const from: ?u64 = if (eql(from_text, "_")) null else try s.variant(st, from_text) orelse return null;
            const to = try s.variant(st, to_text) orelse return null;
            const moves = arrow != null;
            if (moves and !refers_mutably(list)) {
                try s.report(
                    try s.print("`{s}` goes from `{s}` to `{s}`, which only a value borrowed with `&mut` can do", .{ name, from_text, to_text }),
                    "the caller sees the value change only through a `&mut`",
                );
                return null;
            }
            return .{ .union_decl = st, .from = from, .to = to, .moves = moves };
        }
        return null;
    }

    fn variant(s: *System, st: StructDecl, name: []const u8) Allocator.Error!?u64 {
        const i = st.variant_index(name) orelse {
            try s.report(try s.print("`{s}` has no variant `{s}`", .{ st.name, name }), null);
            return null;
        };
        return @as(u64, 1) << @intCast(i);
    }

    // The tagged union `e` is a value of, through any reference
    fn union_of(s: *System, e: Expr) ?StructDecl {
        return s.tagged(s.type_name(e) orelse return null);
    }

    fn type_name(s: *System, e: Expr) ?[]const u8 {
        switch (e) {
            .name => |n| {
                for (s.self.params) |p| if (eql(p.name, n)) return s.named(p.effects);
                for (s.self.locals) |l| if (eql(l.name, n)) return s.named(l.effects);
                for (s.self.captures) |c| if (eql(c.name, n)) {
                    const of = c.of orelse return null;
                    const whole = s.type_name(of) orelse return null;
                    if (c.unwraps) return whole;
                    return element(whole);
                };
                return null;
            },
            .field => |f| {
                const owner = s.find_struct(s.type_name(f.value) orelse return null) orelse return null;
                for (owner.fields) |field| if (eql(field.name, f.name)) return s.named(field.effects);
                return null;
            },
            .deref => |d| return s.type_name(d.*),
            .index => |x| return element(s.type_name(x.value) orelse return null),
            else => return null,
        }
    }

    // The type `effects` write, through references and ownership: `&mut Shape` is a `Shape`
    fn named(s: *System, list: []const Effect) ?[]const u8 {
        for (list) |e| {
            const wraps = eql(e.name, "ref") or eql(e.name, "refmut") or eql(e.name, "own") or eql(e.name, "static");
            if (wraps and e.args.len == 1) return strip(e.args[0]);
        }
        for (list) |e| {
            if (e.args.len > 0) continue;
            if (s.find_struct(e.name) != null or std.mem.startsWith(u8, e.name, "[")) return e.name;
        }
        for (list) |e| if (e.args.len > 0) if (s.tagged(e.name) != null) return e.name;
        return null;
    }

    // The variants that own what they hold
    fn owning(s: *System, st: StructDecl) u64 {
        var out: u64 = 0;
        for (st.fields, 0..) |f, i| if (i < 64 and s.owns(f.effects, 0)) {
            out |= @as(u64, 1) << @intCast(i);
        };
        return out;
    }

    fn owns(s: *System, list: []const Effect, depth: usize) bool {
        if (depth > 8 or has(list, "ref") or has(list, "refmut")) return false;
        for (list) |e| {
            if (eql(
                e.name,
                "own",
            ) or std.mem.startsWith(
                u8,
                e.name,
                "~",
            ) or std.mem.indexOf(
                u8,
                e.name,
                "]~",
            ) != null) return true;
            const st = s.find_struct(e.name) orelse continue;
            if (has(st.effects, "own")) return true;
            for (st.fields) |f| if (s.owns(f.effects, depth + 1)) return true;
        }
        return false;
    }

    // `r.*`, `r.shape` with `r: &mut World`, and `|&mut s|`: a place a reference reaches
    fn through_ref(s: *System, e: Expr) bool {
        return switch (e) {
            .deref => true,
            .field => |f| s.through_ref(f.value),
            .index => |x| s.through_ref(x.value),
            .name => |n| {
                for (s.self.params) |p| if (eql(p.name, n)) return has(p.effects, "ref") or has(p.effects, "refmut");
                for (s.self.locals) |l| if (eql(l.name, n)) return has(l.effects, "ref") or has(l.effects, "refmut");
                for (s.self.captures) |c| if (eql(c.name, n)) return c.kind != .value;
                return false;
            },
            else => false,
        };
    }

    fn all(st: StructDecl) u64 {
        const n = st.fields.len;
        return if (n >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(n)) - 1;
    }

    fn mask(s: *System, masks: *const Masks, path: []const u8, st: StructDecl) u64 {
        return masks.get(path) orelse s.ceilings.get(path) orelse all(st);
    }

    // `path` may now be `bits`, which a name declared with one variant must stay within
    fn set(s: *System, masks: *Masks, path: []const u8, bits: u64, st: StructDecl, why: []const u8) Allocator.Error!void {
        if (s.ceilings.get(path)) |declared| if (bits & ~declared != 0) {
            try s.report(
                try s.print(
                    "`{s}` is declared {s}, but {s} {s}",
                    .{ path, try s.listed(st, declared), why, try s.listed(st, bits & ~declared) },
                ),
                "a name declared with a variant is that variant wherever it's given a value",
            );
            return masks.put(s.arena, path, declared);
        };
        try masks.put(s.arena, path, bits);
    }

    // `circle`, or `square` or `empty`
    fn listed(s: *System, st: StructDecl, bits: u64) Allocator.Error![]const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (st.fields, 0..) |f, i| {
            if (i < 64 and bits & (@as(u64, 1) << @intCast(i)) != 0) try names.append(s.arena, try s.print("`{s}`", .{f.name}));
        }
        if (names.items.len == 0) return "nothing";
        if (names.items.len == 1) return names.items[0];
        const last = names.pop().?;
        return s.print("{s} or {s}", .{ try std.mem.join(s.arena, ", ", names.items), last });
    }

    fn walk(s: *System, stmts: []const Stmt, start: Masks) Allocator.Error!?Masks {
        const place = s.place;
        defer s.place = place;
        var masks = try start.clone(s.arena);
        for (stmts) |stmt| switch (stmt) {
            .at => |p| s.place = p,
            .evaluate => |e| try s.evaluate(&masks, e),
            .if_else => |b| {
                var then_start = try masks.clone(s.arena);
                var else_start = try masks.clone(s.arena);
                if (b.condition) |c| {
                    try s.narrow(&then_start, c, true);
                    try s.narrow(&else_start, c, false);
                }
                const then_end = try s.walk(b.then_body, then_start);
                const else_end = try s.walk(b.else_body, else_start);
                masks = try s.merge(then_end, else_end) orelse return null;
            },
            .loop => |l| masks = try s.loop(l, masks) orelse return null,
            .loop_break, .loop_continue => {
                const exits = &s.loops.items[s.loops.items.len - 1];
                const slot = if (stmt == .loop_break) &exits.breaks else &exits.continues;
                slot.* = try s.merge(slot.*, masks);
                return null;
            },
            .call => |c| masks = try s.handled(c, masks),
            .let_call => |c| masks = try s.handled(c.call, masks),
            .ret, .ret_value, .ret_computed => {
                try s.returning(masks);
                return null;
            },
            .ret_error, .ret_caught => return null,
            .undefined => |x| forget(&masks, x),
            else => {},
        };
        return masks;
    }

    // A call that fails has done nothing, so its handler starts from what was there before; a handler
    // that goes on joins the paths where the call succeeded
    fn handled(s: *System, c: syntax.Call, masks: Masks) Allocator.Error!Masks {
        switch (c.on_error) {
            .handle => |body| return try s.merge(masks, try s.walk(body, masks)) orelse masks,
            .cases => |cases| {
                var out: ?Masks = masks;
                for (cases) |case| out = try s.merge(out, try s.walk(case.body, masks));
                return out orelse masks;
            },
            else => return masks,
        }
    }

    // What one pass leaves at the top of the next, until it stops changing; the variants only grow
    fn loop(s: *System, l: Stmt.Loop, before: Masks) Allocator.Error!?Masks {
        try s.loops.append(s.arena, .{});
        defer _ = s.loops.pop();
        var top = before;
        var exits: ?Masks = null;
        while (true) {
            const tested = try s.walk(l.condition, top) orelse break;
            exits = try s.merge(exits, tested);
            const after = try s.walk(l.body, tested);
            const continues = s.loops.items[s.loops.items.len - 1].continues;
            const next = try s.merge(try s.merge(top, after), continues) orelse break;
            if (same(next, top)) break;
            top = next;
        }
        return s.merge(exits, s.loops.items[s.loops.items.len - 1].breaks);
    }

    // Either path: a value may be what it may be on either, and one missing on either may be anything
    fn merge(s: *System, a: ?Masks, b: ?Masks) Allocator.Error!?Masks {
        const x = a orelse return b;
        const y = b orelse return a;
        var out: Masks = .empty;
        for (x.keys(), x.values()) |k, v| if (y.get(k)) |w| try out.put(s.arena, k, v | w);
        return out;
    }

    fn evaluate(s: *System, masks: *Masks, e: Stmt.Evaluated) Allocator.Error!void {
        try s.uses(masks, e.value);
        if (e.returns) if (s.returned) |declared| {
            const st = s.annotation(s.self.returns).?.union_decl;
            const bits = try s.value_mask(masks, e.value, st);
            if (bits & ~declared != 0) try s.report(
                try s.print(
                    "`{s}` says it returns {s}, but this may be {s}",
                    .{ s.self.name, try s.listed(st, declared), try s.listed(st, bits & ~declared) },
                ),
                try s.print("switch on it, or check it's {s} first", .{try s.listed(st, declared)}),
            );
        };
        if (e.writes) |target| {
            try s.reads_held(masks, target, "written");
            if (try path_of(s.arena, target)) |p| {
                // What a variant owns is its owner's to free, which a reference can't do
                if (s.union_of(target)) |st| if (s.through_ref(target)) {
                    const held = s.owning(st) & s.mask(masks, p, st);
                    if (held != 0) try s.report(
                        try s.print(
                            "`{s}` may be {s}, which owns what it holds, and it's only borrowed here, so replacing it would leak that",
                            .{ p, try s.listed(st, held) },
                        ),
                        "through a reference, give it a new value only where it holds nothing owned, as after a check that it's another variant",
                    );
                };
                try s.given(masks, p, s.type_name(target), e.value);
            }
        }
        const into = e.into orelse return;
        try s.given(masks, into, s.type_name(.{ .name = into }), e.value);
    }

    // `path` given `value` whole: what's known of it now is what the value says, down through a struct
    // literal's fields
    fn given(s: *System, masks: *Masks, path: []const u8, of: ?[]const u8, value: Expr) Allocator.Error!void {
        const before = try masks.clone(s.arena);
        forget(masks, path);
        const name = of orelse return;
        const st = s.find_struct(name) orelse return;
        if (st.kind == .tagged_union) return s.set(
            masks,
            path,
            try s.value_mask(&before, value, st),
            st,
            "here it may be given",
        );
        if (st.kind != .structure or value != .struct_literal) return;
        for (value.struct_literal) |f| for (st.fields) |field| if (eql(field.name, f.name)) {
            try s.given(masks, try s.print("{s}.{s}", .{ path, f.name }), s.named(field.effects), f.value);
        };
    }

    // The variants a value given whole may be
    fn value_mask(s: *System, masks: *const Masks, value: Expr, st: StructDecl) Allocator.Error!u64 {
        switch (value) {
            .literal => |l| if (l == .tag) if (st.variant_index(l.tag.name)) |i| return @as(u64, 1) << @intCast(i),
            .struct_literal => |fields| if (fields.len == 1) if (st.variant_index(fields[0].name)) |i| return @as(u64, 1) << @intCast(i),
            .name, .field, .deref => if (try path_of(s.arena, value)) |p| if (s.union_of(value)) |held| {
                if (eql(held.name, st.name)) return s.mask(masks, p, st);
            },
            .call => |c| if (c.func) |name| if (s.find_fn(name)) |callee| if (s.returns_of(
                callee,
                st,
            )) |bits| return bits,
            // What each arm gives, where it's known which variant was matched
            .choice => |c| {
                const subject = if (c.from_if) null else s.union_of(c.value);
                const at = if (subject != null) try path_of(s.arena, c.value) else null;
                var out: u64 = 0;
                var matched: u64 = 0;
                for (c.arms) |arm| {
                    var inner = try masks.clone(s.arena);
                    if (c.from_if) {
                        try s.narrow(&inner, c.value, arm.patterns.len > 0);
                    } else if (subject) |u| if (at) |p| {
                        var keep: u64 = 0;
                        for (arm.patterns) |pattern| if (is_tag(pattern)) if (u.variant_index(pattern.literal.tag.name)) |i| {
                            keep |= @as(u64, 1) << @intCast(i);
                        };
                        if (arm.patterns.len == 0) keep = all(u) & ~matched;
                        matched |= keep;
                        try inner.put(s.arena, p, s.mask(&inner, p, u) & keep);
                    };
                    const gives = arm.gives orelse continue;
                    out |= try s.value_mask(&inner, gives, st);
                }
                if (out != 0) return out;
            },
            else => {},
        }
        return all(st);
    }

    // What an expression reads and calls, in the order it's worked out
    fn uses(s: *System, masks: *Masks, e: Expr) Allocator.Error!void {
        switch (e) {
            .name, .literal => {},
            .field => |f| {
                try s.uses(masks, f.value);
                try s.reads_held(masks, e, "read");
            },
            // Anything may be given to `s` through `r: &mut Shape = &mut s;`
            .borrow => |b| {
                try s.uses(masks, b.value);
                if (b.exclusive) if (try path_of(s.arena, b.value)) |p| {
                    forget(masks, p);
                    if (s.union_of(b.value)) |st| try s.set(masks, p, all(st), st, "lending it with `&mut` here may leave it");
                };
            },
            .deref => |d| try s.uses(masks, d.*),
            .unary => |u| try s.uses(masks, u.value),
            .binary => |b| {
                try s.uses(masks, b.left);
                // `x == .circle && x.circle > 1.0` reads `x.circle` only where it's there
                if (eql(b.op, "&&") or eql(b.op, "||")) {
                    var right = try masks.clone(s.arena);
                    try s.narrow(&right, b.left, eql(b.op, "&&"));
                    try s.uses(&right, b.right);
                } else try s.uses(masks, b.right);
            },
            .index => |x| {
                try s.uses(masks, x.value);
                try s.uses(masks, x.index);
            },
            .part => |x| {
                try s.uses(masks, x.value);
                try s.uses(masks, x.start);
                if (x.end) |end| try s.uses(masks, end);
            },
            .conversion => |c| try s.uses(masks, c.value),
            .fallback => |f| {
                try s.uses(masks, f.value);
                try s.uses(masks, f.other);
            },
            // Each arm is lowered on its own too, where its captures are read
            .choice => |c| try s.uses(masks, c.value),
            .call => |c| {
                // What a call does with what it borrows is up to its parameters
                if (c.receiver) |r| try s.uses(masks, r.*);
                for (c.args) |a| try s.uses(masks, if (a == .borrow) a.borrow.value else a);
                try s.called(masks, c);
            },
            .struct_literal => |fields| for (fields) |f| try s.uses(masks, f.value),
            .array_literal => |items| for (items) |item| try s.uses(masks, item),
            .other => |parts| for (parts) |p| try s.uses(masks, p),
        }
    }

    // `s.circle`, read or written, must be where `s` is known to be `circle`
    fn reads_held(s: *System, masks: *Masks, e: Expr, how: []const u8) Allocator.Error!void {
        if (e != .field) return;
        const f = e.field;
        const st = s.union_of(f.value) orelse return;
        const i = st.variant_index(f.name) orelse return;
        const owner = try path_of(s.arena, f.value) orelse return s.report(
            try s.print("what `{s}` holds is only {s} from a name, where which variant it is is known", .{ f.name, how }),
            "give it a name first, like `s: Shape = shapes[i];`",
        );
        const now = s.mask(masks, owner, st);
        const bit = @as(u64, 1) << @intCast(i);
        if (now == bit) return;
        try s.report(
            try s.print(
                "`{s}.{s}` can only be {s} while `{s}` is `{s}`, but it may be {s}",
                .{ owner, f.name, how, owner, f.name, try s.listed(st, now & ~bit) },
            ),
            try s.print("switch on it, or check `{s} == .{s}` first", .{ owner, f.name }),
        );
    }

    // A call needs what each parameter says, and leaves a `&mut` one as it says, or as any variant
    fn called(s: *System, masks: *Masks, c: Expr.Called) Allocator.Error!void {
        const callee = s.find_fn(c.func orelse return) orelse return;
        var passed = arguments(c);
        while (passed.next()) |arg| {
            if (arg.index >= callee.params.len) break;
            const param = callee.params[arg.index];
            const value = if (arg.value == .borrow) arg.value.borrow.value else arg.value;
            const p = try path_of(s.arena, value) orelse continue;
            // A struct lent to be changed may have its unions changed
            if (refers_mutably(param.effects)) forget_inside(masks, p);
            const st = s.union_of(value) orelse continue;
            s.quiet = true;
            const w = try s.wanted(param.name, param.effects);
            s.quiet = false;
            if (w) |needs| if (needs.from) |from| {
                const now = s.mask(masks, p, st);
                if (now != from) try s.report(
                    try s.print("`{s}` needs `{s}` to be {s}, but it may be {s}", .{
                        callee.name,
                        p,
                        try s.listed(st, from),
                        try s.listed(st, now & ~from),
                    }),
                    try s.print("switch on it, or check `{s} == .{s}` first", .{ p, st.fields[@ctz(from)].name }),
                );
            };
            if (!refers_mutably(param.effects)) continue;
            const after = if (w) |needs| needs.to.? else all(st);
            try s.set(
                masks,
                p,
                after,
                st,
                try s.print("`{s}` {s}", .{ callee.name, if (w != null) "leaves it" else "may leave it" }),
            );
        }
    }

    // `x == .circle` holds where `x` is `circle`, and doesn't where it's anything else
    fn narrow(s: *System, masks: *Masks, c: Expr, holds: bool) Allocator.Error!void {
        switch (c) {
            .binary => |b| {
                if (eql(b.op, "&&") and holds or eql(b.op, "||") and !holds) {
                    try s.narrow(masks, b.left, holds);
                    try s.narrow(masks, b.right, holds);
                    return;
                }
                const equal = eql(b.op, "==");
                if (!equal and !eql(b.op, "!=")) return;
                const tag = (if (is_tag(b.right)) b.right.literal.tag else if (is_tag(b.left)) b.left.literal.tag else return).name;
                const other = if (is_tag(b.right)) b.left else b.right;
                const st = s.union_of(other) orelse return;
                const i = st.variant_index(tag) orelse return;
                const p = try path_of(s.arena, other) orelse return;
                const bit = @as(u64, 1) << @intCast(i);
                const now = s.mask(masks, p, st);
                try masks.put(s.arena, p, if (equal == holds) now & bit else now & ~bit);
            },
            .unary => |u| if (eql(u.op, "!")) try s.narrow(masks, u.value, !holds),
            else => {},
        }
    }

    // A `&mut` parameter that says a variant must be it wherever the function succeeds
    fn returning(s: *System, masks: Masks) Allocator.Error!void {
        for (s.self.params) |p| {
            if (!refers_mutably(p.effects)) continue;
            const w = try s.wanted(p.name, p.effects) orelse continue;
            const now = s.mask(&masks, p.name, w.union_decl);
            if (now == w.to.?) continue;
            try s.report(
                try s.print("`{s}` says `{s}` ends as {s}, but it can return while it's {s}", .{
                    s.self.name, p.name, try s.listed(w.union_decl, w.to.?), try s.listed(w.union_decl, now & ~w.to.?),
                }),
                try s.print("give it `.{s}` before it returns", .{w.union_decl.fields[@ctz(w.to.?)].name}),
            );
        }
    }
};

// A call's arguments with the parameter each goes to: `s.grow()` passes `s` to the first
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

// `s`, `a.shape`, `s.*` as `s`: where a value is held, as text. Null for what isn't held anywhere.
fn path_of(arena: Allocator, e: Expr) Allocator.Error!?[]const u8 {
    return switch (e) {
        .name => |n| n,
        .field => |f| try std.fmt.allocPrint(arena, "{s}.{s}", .{ try path_of(arena, f.value) orelse return null, f.name }),
        .deref => |d| path_of(arena, d.*),
        else => null,
    };
}

// What was known about what's inside `path` is gone once it's given a new value
fn forget_inside(masks: *Masks, path: []const u8) void {
    var i: usize = 0;
    while (i < masks.count()) {
        const k = masks.keys()[i];
        if (k.len > path.len and std.mem.startsWith(u8, k, path) and k[path.len] == '.') {
            _ = masks.orderedRemove(k);
        } else i += 1;
    }
}

fn forget(masks: *Masks, path: []const u8) void {
    _ = masks.orderedRemove(path);
    forget_inside(masks, path);
}

fn same(a: Masks, b: Masks) bool {
    if (a.count() != b.count()) return false;
    for (a.keys(), a.values()) |k, v| if ((b.get(k) orelse return false) != v) return false;
    return true;
}

fn is_tag(e: Expr) bool {
    return e == .literal and e.literal == .tag;
}

fn refers_mutably(list: []const Effect) bool {
    return has(list, "refmut");
}

fn has(list: []const Effect, name: []const u8) bool {
    for (list) |e| {
        if (eql(e.name, name)) return true;
    }
    return false;
}

// `[4]Shape` and `[]Shape` hold `Shape`s
fn element(name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, "[")) return null;
    const end = std.mem.indexOfScalar(u8, name, ']') orelse return null;
    return strip(name[end + 1 ..]);
}

// `&mut Shape` is a `Shape`
fn strip(written: []const u8) []const u8 {
    var rest = written;
    while (true) {
        const before = rest.len;
        rest = std.mem.trimStart(u8, rest, "&~* ");
        if (std.mem.startsWith(u8, rest, "mut ")) rest = rest["mut ".len..];
        if (rest.len == before) return rest;
    }
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

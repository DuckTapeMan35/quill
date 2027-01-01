const std = @import("std");
const syntax = @import("syntax.zig");
const Diagnostic = @import("checker.zig").Diagnostic;

const Allocator = std.mem.Allocator;
const Expr = syntax.Expr;
const FnDecl = syntax.FnDecl;
const Stmt = syntax.Stmt;

// A local declared with no value, `n: i64;` or `n: i64 = undefined;`, must be given a whole one on
// every path before anything reads it or writes part of it
pub fn check(arena: Allocator, fns: []const FnDecl, diagnostics: *std.ArrayList(Diagnostic)) Allocator.Error!void {
    for (fns) |*f| {
        if (f.compile_time()) continue;
        const body = f.body orelse continue;
        var s: System = .{
            .arena = arena,
            .diagnostics = diagnostics,
            .where = try std.fmt.allocPrint(arena, "fn {s}", .{f.name}),
        };
        _ = try s.walk(body, &.{});
    }
}

// The locals that may have no value yet; null where no path reaches
const Unset = ?[]const []const u8;

const LoopExits = struct { breaks: Unset = null, continues: Unset = null };

const System = struct {
    arena: Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
    where: []const u8,
    place: ?syntax.Place = null, // the statement being checked
    loops: std.ArrayList(LoopExits) = .empty,

    fn report(s: *System, message: []const u8, help: []const u8) Allocator.Error!void {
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

    fn walk(s: *System, stmts: []const Stmt, start: Unset) Allocator.Error!Unset {
        const place = s.place;
        defer s.place = place;
        var unset = start;
        for (stmts) |stmt| {
            const now = unset orelse break;
            switch (stmt) {
                .at => |p| s.place = p,
                .undefined => |x| unset = try with(s.arena, now, x),
                .evaluate => |e| {
                    var names: std.ArrayList([]const u8) = .empty;
                    try read_names(s.arena, &names, e.value);
                    for (names.items) |n| if (contains(now, n)) try s.report(
                        try std.fmt.allocPrint(s.arena, "`{s}` is read, but it may not have a value yet", .{n}),
                        try std.fmt.allocPrint(s.arena, "give it one first on every path, e.g. `{s} = ...;`", .{n}),
                    );
                    // A caught call gives its result once it succeeds, which `let_call` stands for
                    if (e.into) |x| if (!caught(e.value)) {
                        unset = try without(s.arena, now, x);
                    };
                },
                .write => |x| if (contains(now, root(x))) try s.report(
                    try std.fmt.allocPrint(s.arena, "`{s}` may not have a value yet, so part of it can't be written", .{root(x)}),
                    try std.fmt.allocPrint(s.arena, "give it a whole one first, e.g. `{s} = .{{ ... }};`", .{root(x)}),
                ),
                .if_else => |b| unset = try merge(s.arena, try s.walk(b.then_body, now), try s.walk(b.else_body, now)),
                .loop => |l| unset = try s.loop(l, now),
                .loop_break => {
                    const exits = &s.loops.items[s.loops.items.len - 1];
                    exits.breaks = try merge(s.arena, exits.breaks, now);
                    unset = null;
                },
                .loop_continue => {
                    const exits = &s.loops.items[s.loops.items.len - 1];
                    exits.continues = try merge(s.arena, exits.continues, now);
                    unset = null;
                },
                .call => |c| unset = try merge(s.arena, unset, try s.handlers(c, now)),
                .let_call => |c| unset = try merge(s.arena, try without(
                    s.arena,
                    now,
                    c.name,
                ), try s.handlers(
                    c.call,
                    now,
                )),
                .ret, .ret_value, .ret_computed, .ret_error, .ret_caught => unset = null,
                else => {},
            }
        }
        return unset;
    }

    // A handler runs where the failed call was undone, so it starts with what was unset before
    fn handlers(s: *System, c: syntax.Call, before: []const []const u8) Allocator.Error!Unset {
        var out: Unset = null;
        switch (c.on_error) {
            .handle => |body| out = try s.walk(body, before),
            .cases => |cases| for (cases) |case| {
                out = try merge(s.arena, out, try s.walk(case.body, before));
            },
            else => {},
        }
        return out;
    }

    // A pass may or may not run, so the top of the loop sees what was unset before it and after
    // every pass, until that stops growing
    fn loop(s: *System, l: Stmt.Loop, before: []const []const u8) Allocator.Error!Unset {
        try s.loops.append(s.arena, .{});
        defer _ = s.loops.pop();
        var top: []const []const u8 = before;
        var exits: Unset = null;
        while (true) {
            const tested = try s.walk(l.condition, top);
            exits = try merge(s.arena, exits, tested);
            const after = if (tested) |t| try s.walk(l.body, t) else null;
            const next = (try merge(
                s.arena,
                try merge(s.arena, top, after),
                s.loops.items[s.loops.items.len - 1].continues,
            )).?;
            if (next.len == top.len) break;
            top = next;
        }
        return try merge(s.arena, exits, s.loops.items[s.loops.items.len - 1].breaks);
    }
};

fn caught(e: Expr) bool {
    return e == .call and e.call.handled;
}

fn contains(names: []const []const u8, x: []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, x)) return true;
    }
    return false;
}

fn with(arena: Allocator, names: []const []const u8, x: []const u8) Allocator.Error![]const []const u8 {
    if (contains(names, x)) return names;
    const out = try arena.alloc([]const u8, names.len + 1);
    @memcpy(out[0..names.len], names);
    out[names.len] = x;
    return out;
}

fn without(arena: Allocator, names: []const []const u8, x: []const u8) Allocator.Error![]const []const u8 {
    if (!contains(names, x)) return names;
    var out: std.ArrayList([]const u8) = .empty;
    for (names) |n| if (!std.mem.eql(u8, n, x)) try out.append(arena, n);
    return out.items;
}

// What may be unset on either path
fn merge(arena: Allocator, a: Unset, b: Unset) Allocator.Error!Unset {
    const x = a orelse return b;
    const y = b orelse return a;
    var out: []const []const u8 = x;
    for (y) |n| out = try with(arena, out, n);
    return out;
}

fn root(path: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, path, ".[") orelse path.len;
    return path[0..end];
}

// Every name `e` reads: `p.x` reads `p`, and `&n` reads `n`
fn read_names(arena: Allocator, out: *std.ArrayList([]const u8), e: Expr) Allocator.Error!void {
    switch (e) {
        .name => |n| try out.append(arena, n),
        .literal => {},
        .field => |f| try read_names(arena, out, f.value),
        .borrow => |b| try read_names(arena, out, b.value),
        .deref => |d| try read_names(arena, out, d.*),
        .unary => |u| try read_names(arena, out, u.value),
        .binary => |b| {
            try read_names(arena, out, b.left);
            try read_names(arena, out, b.right);
        },
        .index => |x| {
            try read_names(arena, out, x.value);
            try read_names(arena, out, x.index);
        },
        .part => |x| {
            try read_names(arena, out, x.value);
            try read_names(arena, out, x.start);
            if (x.end) |end| try read_names(arena, out, end);
        },
        .conversion => |c| try read_names(arena, out, c.value),
        .fallback => |f| {
            try read_names(arena, out, f.value);
            try read_names(arena, out, f.other);
        },
        .choice => |c| {
            try read_names(arena, out, c.value);
            for (c.arms) |arm| if (arm.gives) |g| try read_names(arena, out, g);
        },
        .call => |c| {
            if (c.receiver) |receiver| try read_names(arena, out, receiver.*);
            for (c.args) |arg| try read_names(arena, out, arg);
        },
        .array_literal, .other => |items| for (items) |item| try read_names(arena, out, item),
        .struct_literal => |fields| for (fields) |f| try read_names(arena, out, f.value),
    }
}

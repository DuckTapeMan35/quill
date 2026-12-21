const std = @import("std");
const ts = @import("tree-sitter");
const parse = @import("parse.zig");

const Allocator = std.mem.Allocator;

pub fn format(arena: Allocator, src: []const u8) error{ OutOfMemory, IncompatibleLanguage, ParseFailed }!?[]const u8 {
    const tree = try parse.parse(src);
    defer tree.destroy();
    if (parse.syntax_error(tree) != null) return null;
    var tokens: std.ArrayList(Token) = .empty;
    var bars: std.AutoHashMapUnmanaged(usize, usize) = .empty;
    try collect(arena, src, tree.rootNode(), &tokens, &bars);
    return try lay_out(arena, tokens.items);
}

const Token = struct {
    text: []const u8,
    kind: []const u8, // `identifier`, or the text of one the grammar spells out, like `(`
    parent: []const u8,
    row: u32,
    end_row: u32,
    column: u32,
    end_column: u32,
    opens_capture: bool = false, // the first `|` of `|x|`
    closes_capture: bool = false,

    fn is(t: Token, text: []const u8) bool {
        return std.mem.eql(u8, t.text, text);
    }

    fn in(t: Token, texts: []const []const u8) bool {
        for (texts) |x| if (t.is(x)) return true;
        return false;
    }

    fn opens(t: Token) bool {
        return t.in(&.{ "(", "[", "{" });
    }

    fn closes(t: Token) bool {
        return t.in(&.{ ")", "]", "}" });
    }

    // A value, or what ends one: `x`, `f()`, `a[0]`, `p.*`, `error`, but not `if (x)`
    fn ends_value(t: Token) bool {
        const kinds = [_][]const u8{ "identifier", "builtin_name", "integer", "float", "string", "char", "self" };
        for (kinds) |k| if (eql(t.kind, k)) return true;
        if (t.is("*") and eql(t.parent, "dereference_expression")) return true;
        if (t.is(")")) {
            const conditions = [_][]const u8{ "if_expression", "if_statement", "while_statement", "for_statement", "switch_expression" };
            for (conditions) |c| if (eql(t.parent, c)) return false;
        }
        return t.in(&.{ ")", "]", "error", "true", "false", "null" });
    }

    // `-x`, `!ok`, `&mut x`, `*T`, `~File`, `?T`, `!void`, `$void`, `[*c]u8`: nothing between it and what follows
    fn prefixes(t: Token) bool {
        const p = t.parent;
        if (t.in(&.{ "-", "!", "~" }) and eql(p, "unary_expression")) return true;
        if (t.is("-") and eql(p, "negative")) return true;
        if (t.is("&") and (eql(p, "borrow_expression") or eql(p, "effect") or eql(p, "capture"))) return true;
        if (t.in(&.{ "*", "~", "[*c]" }) and eql(p, "effect")) return true;
        const markers = [_][]const u8{ "fails_marker", "irrevocable_marker", "nullable_marker" };
        for (markers) |m| if (eql(t.kind, m) or eql(p, m)) return true;
        return false;
    }

    // `<` and `>` of `own<T>`, which aren't comparisons
    fn angle(t: Token) bool {
        return t.in(&.{ "<", ">" }) and !eql(t.parent, "binary_expression");
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// Every token in order, comments included, with what each is part of
fn collect(arena: Allocator, src: []const u8, node: ts.Node, out: *std.ArrayList(Token), bars: *std.AutoHashMapUnmanaged(usize, usize)) Allocator.Error!void {
    const count = node.childCount();
    if (count == 0) {
        if (node.startByte() == node.endByte()) return;
        const parent = node.parent();
        var t: Token = .{
            .text = src[node.startByte()..node.endByte()],
            .kind = node.kind(),
            .parent = if (parent) |p| p.kind() else "",
            .row = node.startPoint().row,
            .end_row = node.endPoint().row,
            .column = node.startPoint().column,
            .end_column = node.endPoint().column,
        };
        // A capture's bars come in pairs, with nothing inside them
        if (t.is("|") and !eql(t.parent, "binary_expression")) if (parent) |p| {
            const seen = try bars.getOrPut(arena, @intFromPtr(p.id));
            if (!seen.found_existing) seen.value_ptr.* = 0;
            t.opens_capture = seen.value_ptr.* % 2 == 0;
            t.closes_capture = !t.opens_capture;
            seen.value_ptr.* += 1;
        };
        return out.append(arena, t);
    }
    var i: u32 = 0;
    while (i < count) : (i += 1) try collect(arena, src, node.child(i).?, out, bars);
}

// Whether there's a space between two tokens on the same line
fn spaced(a: Token, b: Token) bool {
    if (eql(b.kind, "comment")) return true;
    // `while (i < n) : (i += 1)`
    if (b.is(":") and eql(b.parent, "while_statement")) return true;
    if (b.in(&.{ ",", ";", ")", "]", ":" })) return false;
    if (a.in(&.{ "(", "[", ".", ".." }) or b.is("..")) return false;
    if (a.prefixes() or a.opens_capture or b.closes_capture) return false;
    if (b.is(".")) return !a.ends_value();
    if (a.is("{")) return !b.is("}");
    if (b.is("}")) return !a.is("{");
    if (b.is("{")) return true;
    if (a.angle() and a.is("<") or b.angle()) return false;
    // `f(x)`, `a[0]`, `enum(u8)`, but `if (x)`
    if (b.is("(")) return !(a.ends_value() or a.in(&.{ "enum", "union" }));
    if (b.is("[")) return !a.ends_value();
    // `[4]u8` and `[]u8`, where a type follows
    if (a.is("]") and eql(a.parent, "effect")) return false;
    return true;
}

const Open = struct { indent: usize, brace: bool };

fn lay_out(arena: Allocator, tokens: []const Token) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var open: std.ArrayList(Open) = .empty;
    var indent: usize = 0; // of the line being written
    var last_code: ?Token = null;
    for (tokens, 0..) |t, i| {
        if (i > 0) {
            const before = tokens[i - 1];
            var breaks = @min(t.row - before.end_row, 2);
            // No blank line just inside a bracket
            if (breaks == 2 and (before.opens() or t.closes())) breaks = 1;
            if (breaks == 0) {
                // A comment after code keeps the space before it, which lines comments up
                if (eql(t.kind, "comment")) {
                    try out.appendNTimes(arena, ' ', @max(1, t.column -| before.end_column));
                } else if (spaced(before, t)) try out.append(arena, ' ');
            } else {
                try out.appendNTimes(arena, '\n', breaks);
                indent = line_indent(open.items, t, last_code);
                try out.appendNTimes(arena, ' ', 4 * indent);
            }
        }
        try out.appendSlice(arena, t.text);
        if (t.opens()) try open.append(arena, .{ .indent = indent, .brace = t.is("{") });
        if (t.closes()) _ = open.pop();
        if (!eql(t.kind, "comment")) last_code = t;
    }
    try out.append(arena, '\n');
    return out.items;
}

// One more than the line the innermost bracket opened on, or the same for the line that closes it. A
// statement carried onto another line is one further in, as is an arm whose value comes on the next.
fn line_indent(open: []const Open, first: Token, last_code: ?Token) usize {
    const inner = if (open.len > 0) open[open.len - 1] else Open{ .indent = 0, .brace = true };
    if (open.len > 0 and first.closes()) return inner.indent;
    const base = if (open.len > 0) inner.indent + 1 else 0;
    const last = last_code orelse return base;
    const ended = last.in(&.{ ";", "{", "}", ",", "(", "[" });
    return if (inner.brace and !ended) base + 1 else base;
}

fn expect_formatted(src: []const u8, want: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = (try format(arena.allocator(), src)).?;
    try std.testing.expectEqualStrings(want, got);
    try std.testing.expectEqualStrings(want, (try format(arena.allocator(), got)).?);
}

test "spaces are put between words and around operators, and taken out of brackets" {
    try expect_formatted(
        \\fn  f( s :[&mut   Shape,Shape<circle  ->  square>] , b:[*c] const u8)->!void:[io]{
        \\x :[4] u8=.{1,2,3,4};
        \\for(xs)| & mut b |{b . * = - 1 ;}
        \\y=a.b [0]|3;
        \\if(! ok&&n< 2){return error . Nope;}
        \\switch(s){ . circle=>| r |r , else=>{}}
        \\}
    ,
        \\fn f(s: [&mut Shape, Shape<circle -> square>], b: [*c]const u8) -> !void: [io] {
        \\    x: [4]u8 = .{ 1, 2, 3, 4 };
        \\    for (xs) |&mut b| { b.* = -1; }
        \\    y = a.b[0] | 3;
        \\    if (!ok && n < 2) { return error.Nope; }
        \\    switch (s) { .circle => |r| r, else => {} }
        \\}
        \\
    );
}

test "lines are indented by the brackets they're inside, and a statement carried on is one further" {
    try expect_formatted(
        \\Op = enum(u8) {
        \\        add = 1,
        \\  sub,
        \\};
        \\
        \\
        \\
        \\fn f() -> i64 {
        \\
        \\  total: i64 = g(
        \\1,
        \\        2,
        \\    ) +
        \\  3; // what's left
        \\      // and a comment of its own
        \\  return total;
        \\
        \\}
    ,
        \\Op = enum(u8) {
        \\    add = 1,
        \\    sub,
        \\};
        \\
        \\fn f() -> i64 {
        \\    total: i64 = g(
        \\        1,
        \\        2,
        \\    ) +
        \\        3; // what's left
        \\    // and a comment of its own
        \\    return total;
        \\}
        \\
    );
}

test "a file that doesn't parse isn't formatted" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(null, try format(arena.allocator(), "fn f( {"));
}

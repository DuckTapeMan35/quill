const std = @import("std");
const quill = @import("quill");

const Place = quill.report.Place;

fn place(src: []const u8, what: []const u8) Place {
    const start: u32 = @intCast(std.mem.find(u8, src, what).?);
    return .{ .path = "a.qu", .src = src, .start = start, .end = start + @as(u32, @intCast(what.len)) };
}

test "an error shows its line, with what it's about underlined" {
    const src = "fn main() -> void {\n    if (a != b) {\n    }\n}\n";
    try std.testing.expectFmt(
        \\error: `!=` compares numbers
        \\ --> a.qu:2:9
        \\  |
        \\2 |     if (a != b) {
        \\  |         ^^^^^^
        \\  |
        \\  = help: compare what's inside one by one
        \\
    , "{f}", .{quill.report.Diagnostic{
        .message = "`!=` compares numbers",
        .place = place(src, "a != b"),
        .help = "compare what's inside one by one",
    }});
}

test "what's on more than one line is underlined on its first" {
    const src = "\n\n\n\n\n\n\n\n\nfn main() -> void {\n}\n";
    try std.testing.expectFmt(
        \\warning: `main` does nothing
        \\  --> a.qu:10:1
        \\   |
        \\10 | fn main() -> void {
        \\   | ^^^^^^^^^^^^^^^^^^^
        \\
    , "{f}", .{quill.report.Diagnostic{
        .level = .warning,
        .message = "`main` does nothing",
        .place = place(src, "fn main() -> void {\n}"),
    }});
}

test "tabs and letters of more than one byte don't move the line under it" {
    try std.testing.expectFmt(
        "error: no\n --> a.qu:1:8\n  |\n1 | \t\"é\" + b;\n  | \t      ^\n",
        "{f}",
        .{quill.report.Diagnostic{ .message = "no", .place = place("\t\"é\" + b;\n", "b") }},
    );
    // Where something is missing at the end of a file
    const src = "fn";
    try std.testing.expectFmt(
        "error: no\n --> a.qu:1:3\n  |\n1 | fn\n  |   ^\n",
        "{f}",
        .{quill.report.Diagnostic{ .message = "no", .place = .{ .path = "a.qu", .src = src, .start = 2, .end = 2 } }},
    );
}

test "an error in what's made for each type says which" {
    const src = "fn same(T: type) -> bool {}\n";
    try std.testing.expectFmt(
        \\error: no
        \\ --> a.qu:1:4
        \\  |
        \\1 | fn same(T: type) -> bool {}
        \\  |    ^^^^
        \\  |
        \\  = note: in fn same<Q>
        \\  = help: yes
        \\
    , "{f}", .{quill.report.Diagnostic{ .message = "no", .place = place(src, "same"), .where = "fn same<Q>", .help = "yes" }});
}

test "a terminal is shown an error in colour" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const d: quill.report.Diagnostic = .{ .message = "no", .place = place("a + b\n", "b"), .help = "yes" };
    try d.write(.{ .writer = &out.writer, .mode = .escape_codes });
    const blue = "\x1b[1m\x1b[94m";
    const red = "\x1b[1m\x1b[91m";
    const bold = "\x1b[1m";
    const plain = "\x1b[0m";
    try std.testing.expectEqualStrings(
        red ++ "error" ++ plain ++ bold ++ ": no" ++ plain ++ "\n" ++
            " " ++ blue ++ "-->" ++ plain ++ " a.qu:1:5\n" ++
            " " ++ blue ++ " |\n1 |" ++ plain ++ " a + b\n" ++
            " " ++ blue ++ " |" ++ plain ++ "     " ++ red ++ "^" ++ plain ++ "\n" ++
            " " ++ blue ++ " |\n" ++ plain ++
            " " ++ blue ++ " =" ++ plain ++ bold ++ " help" ++ plain ++ ": yes\n",
        out.written(),
    );
}

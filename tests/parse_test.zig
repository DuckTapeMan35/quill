const std = @import("std");
const parse = @import("quill").parse;

fn expect_tree(src: []const u8, expected: []const u8) !void {
    const tree = try parse.parse(src);
    defer tree.destroy();
    try std.testing.expectEqual(null, parse.syntax_error(tree));
    const sexp = try tree.rootNode().toSexp(std.testing.allocator);
    defer std.testing.allocator.free(sexp);
    try std.testing.expectEqualStrings(expected, sexp);
}

fn expect_syntax_error(src: []const u8, line: u32, column: u32) !void {
    const tree = try parse.parse(src);
    defer tree.destroy();
    const at = parse.syntax_error(tree).?.startPoint();
    try std.testing.expectEqual(line, at.row + 1);
    try std.testing.expectEqual(column, at.column + 1);
}

test "an extern function parses" {
    try expect_tree(
        "extern fn alloc() -> !own<Bar>;",
        "(source_file (extern_function name: (identifier) parameters: (parameters) return: (return_spec fails: (fails_marker) value: (effect name: (identifier) (effect_arguments (effect name: (identifier)))))))",
    );
}

test "a missing semicolon is a syntax error at the end of the line" {
    try expect_syntax_error("extern fn alloc() -> !own<Bar>\n", 1, 31);
}

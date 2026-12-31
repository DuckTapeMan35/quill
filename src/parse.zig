const std = @import("std");
const ts = @import("tree-sitter");

const Diagnostic = @import("report.zig").Diagnostic;

extern fn tree_sitter_quill() callconv(.c) *const ts.Language;

// The caller owns the tree
pub fn parse(src: []const u8) error{ IncompatibleLanguage, ParseFailed }!*ts.Tree {
    const parser = ts.Parser.create();
    defer parser.destroy();
    try parser.setLanguage(tree_sitter_quill());
    return parser.parseString(src, null) orelse error.ParseFailed;
}

pub fn syntax_error(tree: *const ts.Tree) ?ts.Node {
    return first_error(tree.rootNode());
}

// What's wrong with the syntax of the file at `path`, if anything is
pub fn check(arena: std.mem.Allocator, tree: *const ts.Tree, path: []const u8, src: []const u8) std.mem.Allocator.Error!?Diagnostic {
    const node = syntax_error(tree) orelse return null;
    const message = if (!node.isMissing())
        "syntax error"
    else if (node.isNamed())
        "something is missing here" // which the grammar only guesses at
    else
        try std.fmt.allocPrint(arena, "expected `{s}`", .{node.kind()});
    return .{ .message = message, .place = .of(path, src, node) };
}

fn first_error(node: ts.Node) ?ts.Node {
    if (node.isError() or node.isMissing()) return node;
    var i: u32 = 0;
    while (node.child(i)) |child| : (i += 1) {
        if (child.hasError() or child.isMissing()) {
            if (first_error(child)) |e| return e;
        }
    }
    return null;
}

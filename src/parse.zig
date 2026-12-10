const std = @import("std");
const ts = @import("tree-sitter");

extern fn tree_sitter_quill() callconv(.c) *const ts.Language;

pub const SyntaxError = struct {
    line: u32,
    column: u32,

    pub fn format(e: SyntaxError, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}:{d}: syntax error", .{ e.line, e.column });
    }
};

// The caller owns the tree
pub fn parse(src: []const u8) error{ IncompatibleLanguage, ParseFailed }!*ts.Tree {
    const parser = ts.Parser.create();
    defer parser.destroy();
    try parser.setLanguage(tree_sitter_quill());
    return parser.parseString(src, null) orelse error.ParseFailed;
}

pub fn syntax_error(tree: *const ts.Tree) ?SyntaxError {
    const node = first_error(tree.rootNode()) orelse return null;
    const point = node.startPoint();
    return .{ .line = point.row + 1, .column = point.column + 1 };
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

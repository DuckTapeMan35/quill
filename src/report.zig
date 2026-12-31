const std = @import("std");
const ts = @import("tree-sitter");
const syntax = @import("syntax.zig");

const Writer = std.Io.Writer;

// From `start` to `end` in the text of the file at `path`
pub const Place = struct {
    path: []const u8,
    src: []const u8,
    start: u32,
    end: u32,

    pub fn of(path: []const u8, src: []const u8, node: ts.Node) Place {
        return .{ .path = path, .src = src, .start = node.startByte(), .end = node.endByte() };
    }

    pub fn line(p: Place) usize {
        return std.mem.count(u8, p.src[0..p.start], "\n") + 1;
    }

    // In characters, so that what's before it can be more than ASCII
    pub fn column(p: Place) usize {
        return characters(p.src[p.line_start()..p.start]) + 1;
    }

    fn line_start(p: Place) usize {
        return if (std.mem.findScalarLast(u8, p.src[0..p.start], '\n')) |i| i + 1 else 0;
    }

    // The line it starts on, with what's there of it underlined
    fn write(p: Place, w: *Writer) Writer.Error!void {
        const from = p.line_start();
        const to = std.mem.findScalarPos(u8, p.src, p.start, '\n') orelse p.src.len;
        const number = p.line();
        const gutter = std.fmt.count("{d}", .{number});
        try w.splatByteAll(' ', gutter);
        try w.print("--> {s}:{d}:{d}\n", .{ p.path, number, p.column() });
        try w.splatByteAll(' ', gutter);
        try w.print(" |\n{d} | {s}\n", .{ number, p.src[from..to] });
        try w.splatByteAll(' ', gutter);
        try w.writeAll(" | ");
        for (p.src[from..p.start]) |c| {
            if (c == '\t') try w.writeByte('\t') else if (starts_character(c)) try w.writeByte(' ');
        }
        const under = if (p.start < to) characters(p.src[p.start..@min(p.end, to)]) else 0;
        try w.splatByteAll('^', @max(1, under));
        try w.writeByte('\n');
    }
};

fn characters(text: []const u8) usize {
    var n: usize = 0;
    for (text) |c| n += @intFromBool(starts_character(c));
    return n;
}

fn starts_character(c: u8) bool {
    return c & 0xc0 != 0x80;
}

pub const Diagnostic = struct {
    level: enum { @"error", warning } = .@"error",
    message: []const u8,
    place: ?Place = null, // when it's about more than what a file says
    where: []const u8 = "", // what it's in: `fn main`, `struct Bar`
    help: ?[]const u8 = null,

    // As `rustc` shows them, with an empty line after
    pub fn format(d: Diagnostic, w: *Writer) Writer.Error!void {
        try w.print("{t}: ", .{d.level});
        try syntax.write_shown(w, d.message);
        try w.writeByte('\n');
        if (d.place) |p| try p.write(w) else if (d.where.len > 0) try w.print(" --> in {s}\n", .{d.where});
        // One place in the source is many functions, when it's in what's made for each type
        const made = d.place != null and std.mem.findAny(u8, d.where, "(<") != null;
        if (!made and d.help == null) return;
        const gutter = if (d.place) |p| std.fmt.count("{d}", .{p.line()}) else 1;
        try w.splatByteAll(' ', gutter);
        try w.writeAll(" |\n");
        if (made) try note(w, gutter, "note: in ", d.where);
        if (d.help) |help| try note(w, gutter, "help: ", help);
    }

    fn note(w: *Writer, gutter: usize, kind: []const u8, text: []const u8) Writer.Error!void {
        try w.splatByteAll(' ', gutter);
        try w.print(" = {s}", .{kind});
        try syntax.write_shown(w, text);
        try w.writeByte('\n');
    }

    // `path:line:column: message`
    pub fn one_line(d: Diagnostic, arena: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
        const p = d.place orelse return d.message;
        return std.fmt.allocPrint(arena, "{s}:{d}:{d}: {s}", .{ p.path, p.line(), p.column(), d.message });
    }
};

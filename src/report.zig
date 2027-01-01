const std = @import("std");
const ts = @import("tree-sitter");
const syntax = @import("syntax.zig");

const Writer = std.Io.Writer;
const Color = std.Io.Terminal.Color;
const Terminal = std.Io.Terminal;

const frame: Color = .bright_blue; // what's around the source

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
    fn write(p: Place, t: Terminal, underlined: Color) Terminal.SetColorError!void {
        const w = t.writer;
        const from = p.line_start();
        const to = std.mem.findScalarPos(u8, p.src, p.start, '\n') orelse p.src.len;
        const number = p.line();
        const gutter = std.fmt.count("{d}", .{number});
        try w.splatByteAll(' ', gutter);
        try paint(t, frame, "-->", .{});
        try w.print(" {s}:{d}:{d}\n", .{ p.path, number, p.column() });
        try w.splatByteAll(' ', gutter);
        try paint(t, frame, " |\n{d} |", .{number});
        try w.print(" {s}\n", .{p.src[from..to]});
        try w.splatByteAll(' ', gutter);
        try paint(t, frame, " |", .{});
        try w.writeByte(' ');
        for (p.src[from..p.start]) |c| {
            if (c == '\t') try w.writeByte('\t') else if (starts_character(c)) try w.writeByte(' ');
        }
        const under = if (p.start < to) characters(p.src[p.start..@min(p.end, to)]) else 0;
        try start(t, underlined);
        try w.splatByteAll('^', @max(1, under));
        try t.setColor(.reset);
        try w.writeByte('\n');
    }
};

pub const Diagnostic = struct {
    level: enum { @"error", warning } = .@"error",
    message: []const u8,
    place: ?Place = null, // when it's about more than what a file says
    where: []const u8 = "", // what it's in: `fn main`, `struct Bar`
    help: ?[]const u8 = null,

    pub fn format(d: Diagnostic, w: *Writer) Writer.Error!void {
        d.write(.{ .writer = w, .mode = .no_color }) catch return error.WriteFailed;
    }

    // As `rustc` shows them, with an empty line after
    pub fn write(d: Diagnostic, t: Terminal) Terminal.SetColorError!void {
        const w = t.writer;
        const color: Color = switch (d.level) {
            .@"error" => .bright_red,
            .warning => .bright_yellow,
        };
        try paint(t, color, "{t}", .{d.level});
        try t.setColor(.bold);
        try w.writeAll(": ");
        try syntax.write_shown(w, d.message);
        try t.setColor(.reset);
        try w.writeByte('\n');
        if (d.place) |p| try p.write(t, color) else if (d.where.len > 0) {
            try paint(t, frame, " -->", .{});
            try w.print(" in {s}\n", .{d.where});
        }
        // One place in the source is many functions, when it's in what's made for each type
        const made = d.place != null and std.mem.findAny(u8, d.where, "(<") != null;
        if (!made and d.help == null) return;
        const gutter = if (d.place) |p| std.fmt.count("{d}", .{p.line()}) else 1;
        try w.splatByteAll(' ', gutter);
        try paint(t, frame, " |\n", .{});
        if (made) try note(t, gutter, "note", &.{ "in ", d.where });
        if (d.help) |help| try note(t, gutter, "help", &.{help});
    }

    fn note(t: Terminal, gutter: usize, kind: []const u8, parts: []const []const u8) Terminal.SetColorError!void {
        try t.writer.splatByteAll(' ', gutter);
        try paint(t, frame, " =", .{});
        try t.setColor(.bold);
        try t.writer.print(" {s}", .{kind});
        try t.setColor(.reset);
        try t.writer.writeAll(": ");
        for (parts) |text| try syntax.write_shown(t.writer, text);
        try t.writer.writeByte('\n');
    }

    // `path:line:column: message`
    pub fn one_line(d: Diagnostic, arena: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
        const p = d.place orelse return d.message;
        return std.fmt.allocPrint(arena, "{s}:{d}:{d}: {s}", .{ p.path, p.line(), p.column(), d.message });
    }
};

fn start(t: Terminal, color: Color) Terminal.SetColorError!void {
    try t.setColor(.bold);
    try t.setColor(color);
}

fn paint(t: Terminal, color: Color, comptime text: []const u8, args: anytype) Terminal.SetColorError!void {
    try start(t, color);
    try t.writer.print(text, args);
    try t.setColor(.reset);
}

fn characters(text: []const u8) usize {
    var n: usize = 0;
    for (text) |c| n += @intFromBool(starts_character(c));
    return n;
}

fn starts_character(c: u8) bool {
    return c & 0xc0 != 0x80;
}

// On standard error, in colour if it's a terminal, unless `NO_COLOR` is set
pub fn show(io: std.Io, diagnostics: []const Diagnostic) std.Io.Cancelable!void {
    var buffer: [4096]u8 = undefined;
    const stderr = try io.lockStderr(&buffer, null);
    defer io.unlockStderr();
    const t = stderr.terminal();
    for (diagnostics) |d| {
        d.write(t) catch return;
        t.writer.writeByte('\n') catch return;
    }
}

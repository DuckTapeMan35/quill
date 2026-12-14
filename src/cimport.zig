const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const clang = @import("clang.zig");

// As Zig's translate-c, what headers declare becomes Quill source: each C function a `pub extern fn`.
// C can do anything, so every one does `io`, and like any extern it's irrevocable. What can't be
// translated yet is kept with the reason, for when it's used.
pub const Translated = union(enum) {
    source: struct { src: []const u8, untranslated: std.StringArrayHashMapUnmanaged([]const u8) },
    failed: []const u8,
};

const source_name = "quill_cimport.c";

pub fn translate(arena: Allocator, dirs: []const []const u8, headers: []const []const u8) Allocator.Error!Translated {
    var code: std.ArrayList(u8) = .empty;
    for (headers) |h| try code.appendSlice(arena, try std.fmt.allocPrint(arena, "#include <{s}>\n", .{h}));
    // Without builtins, `strlen` returns the `size_t` its header says rather than the `unsigned long`
    // clang knows it by
    var args: std.ArrayList([*:0]const u8) = .empty;
    try args.append(arena, "-nostdinc");
    try args.append(arena, "-fno-builtin");
    for (dirs) |d| {
        try args.append(arena, "-isystem");
        try args.append(arena, try arena.dupeSentinel(u8, d, 0));
    }
    const index = clang.clang_createIndex(0, 0) orelse return .{ .failed = "libclang couldn't be started" };
    defer clang.clang_disposeIndex(index);
    var unsaved = [_]clang.UnsavedFile{.{ .filename = source_name, .contents = code.items.ptr, .length = code.items.len }};
    const tu = clang.clang_parseTranslationUnit(
        index,
        source_name,
        args.items.ptr,
        @intCast(args.items.len),
        &unsaved,
        unsaved.len,
        clang.skip_function_bodies,
    ) orelse return .{ .failed = "libclang couldn't read them" };
    defer clang.clang_disposeTranslationUnit(tu);
    for (0..clang.clang_getNumDiagnostics(tu)) |i| {
        const d = clang.clang_getDiagnostic(tu, @intCast(i));
        defer clang.clang_disposeDiagnostic(d);
        if (clang.clang_getDiagnosticSeverity(d) >= clang.severity_error) return .{ .failed = try owned(arena, clang.clang_getDiagnosticSpelling(d)) };
    }
    var t: Translation = .{ .arena = arena };
    _ = clang.clang_visitChildren(clang.clang_getTranslationUnitCursor(tu), visit, &t);
    if (t.out_of_memory) return error.OutOfMemory;
    return .{ .source = .{ .src = t.out.items, .untranslated = t.untranslated } };
}

// Where `zig cc` looks for `<...>`. Programs are linked with it, so the headers are those of the C
// library they get.
pub fn include_dirs(arena: Allocator, io: Io, zig_exe: []const u8) Allocator.Error!?[]const []const u8 {
    const result = std.process.run(arena, io, .{ .argv = &.{ zig_exe, "cc", "-E", "-v", "-x", "c", "/dev/null" } }) catch return null;
    var dirs: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, result.stderr, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "#include <...>")) break;
    }
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, " ")) break;
        try dirs.append(arena, std.mem.trim(u8, line, " "));
    }
    return if (dirs.items.len == 0) null else dirs.items;
}

const Translation = struct {
    arena: Allocator,
    out: std.ArrayList(u8) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    untranslated: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    out_of_memory: bool = false,

    fn print(t: *Translation, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(t.arena, fmt, args);
    }

    fn skip(t: *Translation, name: []const u8, why: []const u8) Allocator.Error!void {
        try t.untranslated.put(t.arena, name, why);
    }

    // C may declare a function more than once
    fn function(t: *Translation, cursor: clang.Cursor) Allocator.Error!void {
        const name = try owned(t.arena, clang.clang_getCursorSpelling(cursor));
        if (t.seen.contains(name)) return;
        try t.seen.put(t.arena, name, {});
        if (keywords.has(name)) return t.skip(name, "its name is a Quill keyword");
        if (clang.clang_Cursor_getStorageClass(cursor) == clang.storage_static or clang.clang_Cursor_isFunctionInlined(cursor) != 0) {
            return t.skip(name, "the header defines it, and C function bodies can't be brought in yet");
        }
        const ty = clang.clang_getCursorType(cursor);
        if (ty.kind == .function_no_proto) return t.skip(name, "it's declared without saying what it takes");
        if (clang.clang_isFunctionTypeVariadic(ty) != 0) return t.skip(name, "it takes any number of arguments");
        var params: std.ArrayList(u8) = .empty;
        const count: usize = @intCast(clang.clang_getNumArgTypes(ty));
        for (0..count) |i| {
            const pt = clang.clang_getArgType(ty, @intCast(i));
            const written = try t.param_type(pt) orelse return t.skip(name, try t.print(
                "its parameter {d} is a `{s}`, which has no Quill type yet",
                .{ i + 1, try owned(t.arena, clang.clang_getTypeSpelling(pt)) },
            ));
            var param = try owned(t.arena, clang.clang_getCursorSpelling(clang.clang_Cursor_getArgument(cursor, @intCast(i))));
            if (param.len == 0 or keywords.has(param)) param = try t.print("arg{d}", .{i + 1});
            if (i > 0) try params.appendSlice(t.arena, ", ");
            try params.appendSlice(t.arena, try t.print("{s}: {s}", .{ param, written }));
        }
        const result = clang.clang_getResultType(ty);
        const returns = if (result.kind == .void) "void" else try t.type_name(result) orelse return t.skip(name, try t.print(
            "it returns a `{s}`, which has no Quill type yet",
            .{try owned(t.arena, clang.clang_getTypeSpelling(result))},
        ));
        try t.out.appendSlice(t.arena, try t.print("pub extern fn {s}({s}) -> {s}: [io];\n", .{ name, params.items, returns }));
    }

    // An array parameter is a pointer to its first item, as C has it
    fn param_type(t: *Translation, ty: clang.Type) Allocator.Error!?[]const u8 {
        if (ty.kind != .constant_array and ty.kind != .incomplete_array) return t.type_name(ty);
        return t.pointer_to(clang.clang_getArrayElementType(ty));
    }

    fn pointer_to(t: *Translation, pointee: clang.Type) Allocator.Error!?[]const u8 {
        const inner = try t.type_name(pointee) orelse return null;
        const constant = if (clang.clang_isConstQualifiedType(pointee) != 0) "const " else "";
        return try t.print("[*c]{s}{s}", .{ constant, inner });
    }

    // `char` is `u8`, as in Zig, so `const char *` is `[*c]const u8`
    fn type_name(t: *Translation, ty: clang.Type) Allocator.Error!?[]const u8 {
        switch (ty.kind) {
            .elaborated => return t.type_name(clang.clang_Type_getNamedType(ty)),
            .typedef => {
                if (sized.get(try owned(t.arena, clang.clang_getTypedefName(ty)))) |quill| return quill;
                return t.type_name(clang.clang_getCanonicalType(ty));
            },
            .@"enum" => return t.type_name(clang.clang_getEnumDeclIntegerType(clang.clang_getTypeDeclaration(ty))),
            .pointer => return t.pointer_to(clang.clang_getPointeeType(ty)),
            .char_s, .char_u, .uchar => return "u8",
            .schar => return "c_char",
            .short => return "c_short",
            .ushort => return "c_ushort",
            .int => return "c_int",
            .uint => return "c_uint",
            .long => return "c_long",
            .ulong => return "c_ulong",
            .longlong => return "c_longlong",
            .ulonglong => return "c_ulonglong",
            .double => return "f64",
            else => return null,
        }
    }
};

fn visit(cursor: clang.Cursor, _: clang.Cursor, data: ?*anyopaque) callconv(.c) clang.ChildVisit {
    const t: *Translation = @ptrCast(@alignCast(data.?));
    if (clang.clang_getCursorKind(cursor) != clang.function_decl) return .@"continue";
    t.function(cursor) catch {
        t.out_of_memory = true;
        return .@"break";
    };
    return .@"continue";
}

fn owned(arena: Allocator, s: clang.String) Allocator.Error![]const u8 {
    defer clang.clang_disposeString(s);
    const text = clang.clang_getCString(s) orelse return "";
    return arena.dupe(u8, std.mem.span(text));
}

// Sizes C names apart from the type under them, as Zig does
const sized = std.StaticStringMap([]const u8).initComptime(.{
    .{ "size_t", "usize" },
    .{ "uintptr_t", "usize" },
    .{ "ssize_t", "isize" },
    .{ "ptrdiff_t", "isize" },
    .{ "intptr_t", "isize" },
});

const keywords = std.StaticStringMap(void).initComptime(.{
    .{"break"},  .{"catch"},  .{"const"}, .{"continue"}, .{"else"}, .{"error"},
    .{"extern"}, .{"false"},  .{"fn"},    .{"for"},      .{"if"},   .{"mut"},
    .{"null"},   .{"orelse"}, .{"pub"},   .{"return"},   .{"self"}, .{"struct"},
    .{"switch"}, .{"true"},   .{"try"},   .{"while"},
});

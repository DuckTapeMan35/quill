const std = @import("std");
const Allocator = std.mem.Allocator;
const clang = @import("clang.zig");
const libc = @import("libc");

// As Zig's translate-c, what headers declare becomes Quill source: each C function a `pub extern fn`,
// and each struct one takes or gives a `pub` struct. C can do anything, so every function does `io`,
// and like any extern it's irrevocable. What can't be translated yet is kept with the reason, for when
// it's used.
pub const Translated = union(enum) {
    source: struct {
        src: []const u8,
        untranslated: std.StringArrayHashMapUnmanaged([]const u8),
        headers: []const []const u8, // the path of each, and of all they include
    },
    failed: []const u8,
};

const source_name = "quill_cimport.c";

pub fn translate(arena: Allocator, c_headers_dir: []const u8, include_dirs: []const []const u8, headers: []const []const u8) Allocator.Error!Translated {
    var code: std.ArrayList(u8) = .empty;
    for (headers) |h| try code.appendSlice(arena, try std.fmt.allocPrint(arena, "#include <{s}>\n", .{h}));
    // Without builtins, `strlen` returns the `size_t` its header says rather than the `unsigned long`
    // clang knows it by. The C library's headers are those of the one programs are linked against.
    var args: std.ArrayList([*:0]const u8) = .empty;
    try args.append(arena, "-nostdinc");
    try args.append(arena, "-fno-builtin");
    for (include_dirs) |d| {
        try args.append(arena, "-I");
        try args.append(arena, try arena.dupeSentinel(u8, d, 0));
    }
    for ([_][]const u8{c_headers_dir} ++ libc.include_dirs) |d| {
        try args.append(arena, "-isystem");
        try args.append(arena, try arena.dupeSentinel(u8, d, 0));
    }
    const index = clang.clang_createIndex(0, 0) orelse return .{ .failed = "libclang couldn't be started" };
    defer clang.clang_disposeIndex(index);
    var unsaved = [_]clang.UnsavedFile{.{
        .filename = source_name,
        .contents = code.items.ptr,
        .length = code.items.len,
    }};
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
        if (clang.clang_getDiagnosticSeverity(d) >= clang.severity_error) return .{
            .failed = try owned(arena, clang.clang_getDiagnosticSpelling(d)),
        };
    }
    var t: Translation = .{ .arena = arena };
    _ = clang.clang_visitChildren(clang.clang_getTranslationUnitCursor(tu), visit, &t);
    clang.clang_getInclusions(tu, included, &t);
    if (t.out_of_memory) return error.OutOfMemory;
    return .{ .source = .{ .src = t.out.items, .untranslated = t.untranslated, .headers = t.headers.items } };
}

fn included(file: ?*anyopaque, _: ?*anyopaque, depth: c_uint, data: ?*anyopaque) callconv(.c) void {
    if (depth == 0) return; // `source_name`
    const t: *Translation = @ptrCast(@alignCast(data.?));
    const path = owned(t.arena, clang.clang_getFileName(file)) catch {
        t.out_of_memory = true;
        return;
    };
    t.headers.append(t.arena, path) catch {
        t.out_of_memory = true;
    };
}

const Translation = struct {
    arena: Allocator,
    out: std.ArrayList(u8) = .empty,
    headers: std.ArrayList([]const u8) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    // A struct, by the name clang gives it everywhere ("c:@S@Color"): its Quill name, or null when it can't be one
    records: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    record_problems: std.StringHashMapUnmanaged([]const u8) = .empty, // why it can't be one
    aliases: std.StringHashMapUnmanaged(void) = .empty,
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
                "its parameter {d} is a `{s}`, {s}",
                .{ i + 1, try owned(t.arena, clang.clang_getTypeSpelling(pt)), try t.unusable(pt) },
            ));
            var param = try owned(t.arena, clang.clang_getCursorSpelling(clang.clang_Cursor_getArgument(cursor, @intCast(i))));
            if (param.len == 0 or keywords.has(param)) param = try t.print("arg{d}", .{i + 1});
            if (i > 0) try params.appendSlice(t.arena, ", ");
            try params.appendSlice(t.arena, try t.print("{s}: {s}", .{ param, written }));
        }
        const result = clang.clang_getResultType(ty);
        const returns = if (result.kind == .void) "void" else try t.type_name(result) orelse return t.skip(name, try t.print(
            "it returns a `{s}`, {s}",
            .{ try owned(t.arena, clang.clang_getTypeSpelling(result)), try t.unusable(result) },
        ));
        try t.out.appendSlice(t.arena, try t.print("pub extern fn {s}({s}) -> {s}: [io];\n", .{ name, params.items, returns }));
    }

    // Why a type has no Quill type: a struct says why it can't be one
    fn unusable(t: *Translation, ty: clang.Type) Allocator.Error![]const u8 {
        const under = clang.clang_getCanonicalType(ty);
        if (under.kind == .record) if (t.record_problems.get(try record_key(t.arena, under))) |why| {
            return t.print("which can't be brought in: {s}", .{why});
        };
        return "which has no Quill type yet";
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
                const name = try owned(t.arena, clang.clang_getTypedefName(ty));
                if (sized.get(name)) |quill| return quill;
                const under = clang.clang_getCanonicalType(ty);
                if (under.kind != .record) return t.type_name(under);
                // `typedef Camera3D Camera;` is an alias of the struct
                const quill = try t.record(under, name) orelse {
                    if (t.record_problems.get(try record_key(t.arena, under))) |why| try t.skip(name, why);
                    return null;
                };
                if (!std.mem.eql(u8, quill, name) and !keywords.has(name) and !t.aliases.contains(name)) {
                    try t.aliases.put(t.arena, name, {});
                    try t.out.appendSlice(t.arena, try t.print("pub {s} = {s};\n", .{ name, quill }));
                }
                return quill;
            },
            .record => return t.record(ty, null),
            .bool => return "bool",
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
            .float => return "f32",
            .double => return "f64",
            else => return null,
        }
    }

    // A C struct is a Quill one with the same fields in the same order, so it's laid out as C has it, and
    // a C union is a Quill union with no tag. It's named by its own name, or by its typedef's when it has none.
    fn record(t: *Translation, ty: clang.Type, typedef_name: ?[]const u8) Allocator.Error!?[]const u8 {
        const key = try record_key(t.arena, ty);
        if (t.records.get(key)) |known| return known;
        const own_name = try owned(t.arena, clang.clang_getCursorSpelling(clang.clang_getTypeDeclaration(ty)));
        const unnamed = own_name.len == 0 or std.mem.indexOfAny(u8, own_name, " ()") != null;
        const name = if (!unnamed) own_name else typedef_name orelse own_name;
        // Named already, for a field that points back at it
        try t.records.put(t.arena, key, name);
        var fields: std.ArrayList(u8) = .empty;
        const why = try t.struct_fields(ty, name, &fields);
        if (why) |w| {
            try t.records.put(t.arena, key, null);
            try t.record_problems.put(t.arena, key, w);
            try t.skip(name, w);
            return null;
        }
        const kind = if (clang.clang_getCursorKind(clang.clang_getTypeDeclaration(ty)) == clang.union_decl) "union" else "struct";
        try t.out.appendSlice(t.arena, try t.print("pub {s} = {s} {{\n{s}}};\n", .{ name, kind, fields.items }));
        return name;
    }

    // Why a struct can't be brought in, or null when its fields are written to `out`
    fn struct_fields(t: *Translation, ty: clang.Type, name: []const u8, out: *std.ArrayList(u8)) Allocator.Error!?[]const u8 {
        if (name.len == 0 or std.mem.indexOfAny(u8, name, " ()") != null) return "it has no name";
        if (keywords.has(name)) return "its name is a Quill keyword";
        if (clang.clang_Type_getSizeOf(ty) < 0) return "the header doesn't say what's in it";
        // A union's fields have no `pub`
        const is_union = clang.clang_getCursorKind(clang.clang_getTypeDeclaration(ty)) == clang.union_decl;
        var found: Fields = .{ .arena = t.arena };
        _ = clang.clang_Type_visitFields(ty, field_visit, &found);
        if (found.out_of_memory) return error.OutOfMemory;
        for (found.cursors.items) |field| {
            const field_name = try owned(t.arena, clang.clang_getCursorSpelling(field));
            if (clang.clang_Cursor_isBitField(field) != 0) return try t.print("its field `{s}` is a bit field", .{field_name});
            if (keywords.has(field_name)) return try t.print("its field `{s}` is named with a Quill keyword", .{field_name});
            const field_ty = clang.clang_getCursorType(field);
            const written = try t.field_type(field_ty) orelse return try t.print(
                "its field `{s}` is a `{s}`, which has no Quill type yet",
                .{ field_name, try owned(t.arena, clang.clang_getTypeSpelling(field_ty)) },
            );
            try out.appendSlice(t.arena, try t.print("    {s}{s}: {s},\n", .{ if (is_union) "" else "pub ", field_name, written }));
        }
        return null;
    }

    // An array in a struct is its items, in place
    fn field_type(t: *Translation, ty: clang.Type) Allocator.Error!?[]const u8 {
        const under = clang.clang_getCanonicalType(ty);
        if (under.kind != .constant_array) return t.type_name(ty);
        const item = try t.field_type(clang.clang_getArrayElementType(under)) orelse return null;
        return try t.print("[{d}]{s}", .{ clang.clang_getArraySize(under), item });
    }
};

const Fields = struct { arena: Allocator, cursors: std.ArrayList(clang.Cursor) = .empty, out_of_memory: bool = false };

fn field_visit(cursor: clang.Cursor, data: ?*anyopaque) callconv(.c) c_int {
    const found: *Fields = @ptrCast(@alignCast(data.?));
    found.cursors.append(found.arena, cursor) catch {
        found.out_of_memory = true;
        return 0;
    };
    return 1;
}

fn visit(cursor: clang.Cursor, _: clang.Cursor, data: ?*anyopaque) callconv(.c) clang.ChildVisit {
    const t: *Translation = @ptrCast(@alignCast(data.?));
    if (clang.clang_getCursorKind(cursor) != clang.function_decl) return .@"continue";
    t.function(cursor) catch {
        t.out_of_memory = true;
        return .@"break";
    };
    return .@"continue";
}

// How clang names a struct however it's spelled where it's used, which differs between versions
fn record_key(arena: Allocator, ty: clang.Type) Allocator.Error![]const u8 {
    return owned(arena, clang.clang_getCursorUSR(clang.clang_getTypeDeclaration(clang.clang_getCanonicalType(ty))));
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
    .{"break"},  .{"catch"},  .{"const"},  .{"continue"}, .{"else"},   .{"enum"},
    .{"error"},  .{"extern"}, .{"false"},  .{"fn"},       .{"for"},    .{"if"},
    .{"mut"},    .{"null"},   .{"orelse"}, .{"pub"},      .{"return"}, .{"self"},
    .{"struct"}, .{"switch"}, .{"true"},   .{"try"},      .{"union"},  .{"while"},
});

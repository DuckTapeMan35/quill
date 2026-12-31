const std = @import("std");
const quill = @import("quill");

const io = std.testing.io;

test "a `build.qu.ill` says where each dependency is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const read = try quill.manifest.read_source(arena.allocator(), io, "tests",
        \\// What this project needs
        \\.{
        \\    .dependencies = .{
        \\        .steps = .{ .path = "build" },
        \\        .again = .{ .path = "../tests/build/.", .options = .{ .twice = true, .to = 0x10, .name = "a b" } },
        \\    },
        \\}
        \\
    );
    try std.testing.expectEqualDeep(&[_]quill.manifest.Dependency{
        .{ .name = "steps", .path = "tests/build" },
        .{ .name = "again", .path = "tests/build", .options = &.{
            .{ .name = "twice", .value = "true" },
            .{ .name = "to", .value = "16" },
            .{ .name = "name", .value = "a b" },
        } },
    }, read.dependencies);
    try std.testing.expectEqual(0, (try quill.manifest.read(arena.allocator(), io, "tests")).dependencies.len);
}

test "a `build.qu.ill` that can't be used says what's wrong and where" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Refused = struct { src: []const u8, why: []const u8 };
    for ([_]Refused{
        .{ .src = "", .why = "1:1: a `build.qu.ill` holds `.{ .dependencies = .{ ... } }`" },
        .{ .src = "std = @import(\"std\");\n", .why = "1:1: a `build.qu.ill` holds `.{ .dependencies = .{ ... } }`" },
        .{ .src = ".{ .dependencies = }", .why = "1:19: something is missing here" },
        .{ .src = ".{ .packages = .{} }", .why = "1:4: a `build.qu.ill` has no `.packages`, only `.dependencies`" },
        .{
            .src = ".{ .dependencies = \"../taylib\" }",
            .why = "1:20: dependencies are given by name, like `.taylib = .{ .path = \"../taylib\" }`",
        },
        .{
            .src = ".{\n    .dependencies = .{ .taylib = .{} },\n}",
            .why = "2:34: a dependency says where it is, like `.{ .path = \"../taylib\" }`",
        },
        .{ .src = ".{ .dependencies = .{ .taylib = .{ .url = \"x\" } } }", .why = "1:36: a dependency has no `.url`, only `.path` and `.options`" },
        .{
            .src = ".{ .dependencies = .{ .taylib = .{ .path = 3 } } }",
            .why = "1:44: a dependency's `.path` is a string, like `\"../taylib\"`",
        },
        .{
            .src = ".{ .dependencies = .{ .taylib = .{ .path = \"missing\" } } }",
            .why = "1:44: the dependency `taylib` should have a `build.qu` in `tests/missing`, but it can't be read",
        },
        .{
            .src = ".{ .dependencies = .{ .taylib = .{ .path = \"build\", .options = .{ .gui = .no } } } }",
            .why = "1:74: an option is `true`, `false`, a number or a string",
        },
        .{
            .src = ".{ .dependencies = .{ .a = .{ .path = \"build\" }, .a = .{ .path = \"build\" } } }",
            .why = "1:50: `.a` is given twice",
        },
    }) |r| {
        const read = try quill.manifest.read_source(arena.allocator(), io, "tests", r.src);
        try std.testing.expectEqual(1, read.rejected.len);
        const why = try std.mem.concat(arena.allocator(), u8, &.{ "tests/build.qu.ill:", r.why });
        try std.testing.expectEqualStrings(why, try read.rejected[0].one_line(arena.allocator()));
    }
}

test "a build has every project it depends on once, after what each needs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const at = try std.fs.path.join(alloc, &.{ ".zig-cache/tmp", &tmp.sub_path });
    const Needs = struct { project: []const u8, others: []const []const u8 };
    for ([_]Needs{
        .{ .project = "game", .others = &.{ "taylib", "colors" } },
        .{ .project = "taylib", .others = &.{ "shapes", "colors" } },
        .{ .project = "shapes", .others = &.{} },
        .{ .project = "colors", .others = &.{} },
        .{ .project = "chicken", .others = &.{"egg"} },
        .{ .project = "egg", .others = &.{"chicken"} },
    }) |n| {
        var src: std.ArrayList(u8) = .empty;
        try src.appendSlice(alloc, ".{ .dependencies = .{");
        for (n.others) |other| try src.print(alloc, " .{s} = .{{ .path = \"../{s}\" }},", .{ other, other });
        try src.appendSlice(alloc, " } }\n");
        const dir = try tmp.dir.createDirPathOpen(io, n.project, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "build.qu", .data = "" });
        try dir.writeFile(io, .{ .sub_path = quill.manifest.file_name, .data = src.items });
    }
    const game = (try quill.manifest.projects(alloc, io, try std.fs.path.join(alloc, &.{ at, "game" }))).projects;
    try std.testing.expectEqual(4, game.len);
    for ([_][]const u8{ "shapes", "colors", "taylib", "game" }, game) |name, p| {
        try std.testing.expectEqualStrings(try std.fs.path.join(alloc, &.{ at, name }), p.dir);
        const imported = if (std.mem.eql(u8, name, "game")) "project" else try std.mem.concat(alloc, u8, &.{ name, "_build" });
        try std.testing.expectEqualStrings(imported, p.name);
    }
    const circle = (try quill.manifest.projects(alloc, io, try std.fs.path.join(alloc, &.{ at, "egg" }))).rejected;
    try std.testing.expectEqual(1, circle.len);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(
        alloc,
        "a project can't depend on itself: `{s}/egg` needs `{s}/chicken`, which needs `{s}/egg`",
        .{ at, at, at },
    ), circle[0].message);
}

test "options go to the same dependency from all that need it, and the project being built has the last word" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const at = try std.fs.path.join(alloc, &.{ ".zig-cache/tmp", &tmp.sub_path });
    const Says = struct { project: []const u8, src: []const u8 };
    for ([_]Says{
        .{ .project = "words", .src = ".{}" },
        .{ .project = "a", .src = ".{ .dependencies = .{ .words = .{ .path = \"../words\", .options = .{ .n = 1, .x = 1 } } } }" },
        .{ .project = "b", .src = ".{ .dependencies = .{ .words = .{ .path = \"../words\", .options = .{ .n = 1, .x = 2 } } } }" },
        .{ .project = "unsaid", .src = ".{ .dependencies = .{ .a = .{ .path = \"../a\" }, .b = .{ .path = \"../b\" } } }" },
        .{
            .project = "said",
            .src = ".{ .dependencies = .{ .a = .{ .path = \"../a\" }, .b = .{ .path = \"../b\" }," ++
                " .words = .{ .path = \"../words\", .options = .{ .x = 3 } } } }",
        },
    }) |s| {
        const dir = try tmp.dir.createDirPathOpen(io, s.project, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "build.qu", .data = "" });
        try dir.writeFile(io, .{ .sub_path = quill.manifest.file_name, .data = s.src });
    }
    const said = (try quill.manifest.projects(alloc, io, try std.fs.path.join(alloc, &.{ at, "said" }))).projects;
    try std.testing.expectEqualStrings("words_build", said[0].name);
    try std.testing.expectEqualDeep(&[_]quill.manifest.Option{
        .{ .name = "x", .value = "3" },
        .{ .name = "n", .value = "1" },
    }, said[0].options);
    const unsaid = (try quill.manifest.projects(alloc, io, try std.fs.path.join(alloc, &.{ at, "unsaid" }))).rejected;
    try std.testing.expectEqual(1, unsaid.len);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(
        alloc,
        "`{s}/words` is given `1` as its option `x` by `{s}/a`, and `2` by `{s}/b`: say which in `build.qu.ill`",
        .{ at, at, at },
    ), unsaid[0].message);
}

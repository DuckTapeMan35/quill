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
        \\        .again = .{ .path = "../tests/build/." },
        \\    },
        \\}
        \\
    );
    try std.testing.expectEqualDeep(&[_]quill.manifest.Dependency{
        .{ .name = "steps", .path = "tests/build" },
        .{ .name = "again", .path = "tests/build" },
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
        .{ .src = ".{ .dependencies = }", .why = "1:19: syntax error" },
        .{ .src = ".{ .packages = .{} }", .why = "1:4: a `build.qu.ill` has no `.packages`, only `.dependencies`" },
        .{
            .src = ".{ .dependencies = \"../taylib\" }",
            .why = "1:20: dependencies are given by name, like `.taylib = .{ .path = \"../taylib\" }`",
        },
        .{
            .src = ".{\n    .dependencies = .{ .taylib = .{} },\n}",
            .why = "2:34: a dependency says where it is, like `.{ .path = \"../taylib\" }`",
        },
        .{ .src = ".{ .dependencies = .{ .taylib = .{ .url = \"x\" } } }", .why = "1:36: a dependency has no `.url`, only `.path`" },
        .{
            .src = ".{ .dependencies = .{ .taylib = .{ .path = 3 } } }",
            .why = "1:44: a dependency's `.path` is a string, like `\"../taylib\"`",
        },
        .{
            .src = ".{ .dependencies = .{ .taylib = .{ .path = \"missing\" } } }",
            .why = "1:44: the dependency `taylib` should have a `build.qu` in `tests/missing`, but it can't be read",
        },
        .{
            .src = ".{ .dependencies = .{ .a = .{ .path = \"build\" }, .a = .{ .path = \"build\" } } }",
            .why = "1:50: `.a` is given twice",
        },
    }) |r| {
        const read = try quill.manifest.read_source(arena.allocator(), io, "tests", r.src);
        try std.testing.expectEqual(1, read.rejected.len);
        const why = try std.mem.concat(arena.allocator(), u8, &.{ "tests/build.qu.ill:", r.why });
        try std.testing.expectEqualStrings(why, read.rejected[0]);
    }
}

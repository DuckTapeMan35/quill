const std = @import("std");
const syntax = @import("quill").syntax;

const Arg = syntax.Arg;
const FnDecl = syntax.FnDecl;

// extern fn alloc() -> !own<Bar>;
const alloc: FnDecl = .{
    .name = "alloc",
    .returns = &.{.{ .name = "own", .args = &.{"Bar"} }},
    .effects = &.{.{ .name = "fails" }},
    .body = null,
};

// extern fn free(x: [own<Bar>, frees]) -> void;
const free: FnDecl = .{
    .name = "free",
    .params = &.{.{ .name = "x", .effects = &.{ .{ .name = "own", .args = &.{"Bar"} }, .{ .name = "frees" } } }},
    .body = null,
};

// fn free_bar(bar: [own<Bar>, frees]) -> void { free(bar); }
const free_bar: FnDecl = .{
    .name = "free_bar",
    .params = &.{.{ .name = "bar", .effects = &.{ .{ .name = "own", .args = &.{"Bar"} }, .{ .name = "frees" } } }},
    .body = &.{.{ .call = .{ .func = "free", .args = &.{.{ .value = "bar" }} } }},
};

// fn caller() -> !void {
//     Bar bar = try Bar.init();
//     bar.try_deinit() catch {
//         bar.x = 0;
//         bar.deinit();
//     };
// }
const caller: FnDecl = .{
    .name = "caller",
    .effects = &.{.{ .name = "fails" }},
    .body = &.{
        .{ .let_call = .{ .name = "bar", .call = .{ .func = "Bar.init", .on_error = .propagate } } },
        .{ .call = .{ .func = "Bar.try_deinit", .args = &.{.{ .value = "bar" }}, .on_error = .{ .handle = &.{
            .{ .write = "bar" },
            .{ .call = .{ .func = "Bar.deinit", .args = &.{.{ .value = "bar" }} } },
        } } } },
    },
};

test "a function can fail when it has the fails effect" {
    try std.testing.expect(!free_bar.can_fail());
    try std.testing.expect(caller.can_fail());
    try std.testing.expect(alloc.can_fail());
}

test "extern functions have no body" {
    try std.testing.expect(alloc.body == null);
    try std.testing.expect(free_bar.body != null);
}

test "every kind of argument knows the name it refers to" {
    try std.testing.expectEqualStrings("x", (Arg{ .value = "x" }).name());
    try std.testing.expectEqualStrings("x", (Arg{ .ref_mut = "x" }).name());
}

test "arguments print as they are written" {
    try std.testing.expectFmt("x", "{f}", .{Arg{ .value = "x" }});
    try std.testing.expectFmt("&x", "{f}", .{Arg{ .ref = "x" }});
    try std.testing.expectFmt("&mut x", "{f}", .{Arg{ .ref_mut = "x" }});
}

test "an argument can be built from its kind" {
    try std.testing.expectEqual(Arg{ .ref_mut = "x" }, Arg.of(.ref_mut, "x"));
}

test "irrevocable implies fails and io" {
    const save: FnDecl = .{ .name = "save", .effects = &.{.{ .name = "irrevocable" }}, .body = null };
    try std.testing.expect(save.can_fail());
    try std.testing.expect(save.does_io());
}

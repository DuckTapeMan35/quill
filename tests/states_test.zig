const std = @import("std");
const HeapSet = @import("quill").states.HeapSet;

test "a value freed on only one path is not exactly Live" {
    const after_if = HeapSet.just(.live).merge(.just(.freed));
    try std.testing.expect(!after_if.is_exactly(.live));
    try std.testing.expect(HeapSet.just(.live).is_exactly(.live));
}

test "merging a set with itself changes nothing" {
    const freed = HeapSet.just(.freed);
    try std.testing.expect(freed.merge(freed).is_exactly(.freed));
}

test "sets print as {Live, Freed}" {
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{f}", .{HeapSet.just(.live).merge(.just(.freed))});
    try std.testing.expectEqualStrings("{Live, Freed}", text);
}

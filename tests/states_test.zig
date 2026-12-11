const std = @import("std");
const StateSet = @import("quill").states.StateSet;

test "a value freed on only one path is not exactly Live" {
    const after_if = StateSet.just(.live).merge(.just(.freed));
    try std.testing.expect(!after_if.is_exactly(.live));
    try std.testing.expect(StateSet.just(.live).is_exactly(.live));
}

test "merging a set with itself changes nothing" {
    const freed = StateSet.just(.freed);
    try std.testing.expect(freed.merge(freed).is_exactly(.freed));
}

test "sets print as {Live, Freed}" {
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{f}", .{StateSet.just(.live).merge(.just(.freed))});
    try std.testing.expectEqualStrings("{Live, Freed}", text);
}

const std = @import("std");

pub const Heap = enum { live, freed, moved, changed };

pub const HeapSet = struct {
    set: std.EnumSet(Heap),

    pub fn just(h: Heap) HeapSet {
        return .{ .set = .initOne(h) };
    }

    pub fn merge(a: HeapSet, b: HeapSet) HeapSet {
        return .{ .set = a.set.unionWith(b.set) };
    }

    pub fn is_exactly(s: HeapSet, h: Heap) bool {
        return s.set.eql(.initOne(h));
    }

    pub fn format(s: HeapSet, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("{");
        var it = s.set.iterator();
        var first = true;
        while (it.next()) |h| {
            if (!first) try w.writeAll(", ");
            first = false;
            try w.writeAll(switch (h) {
                .live => "Live",
                .freed => "Freed",
                .moved => "Moved",
                .changed => "Changed",
            });
        }
        try w.writeAll("}");
    }
};

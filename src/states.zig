const std = @import("std");

pub const State = enum { live, freed, moved, changed };

pub const StateSet = struct {
    set: std.EnumSet(State),

    pub fn just(state: State) StateSet {
        return .{ .set = .initOne(state) };
    }

    pub fn merge(a: StateSet, b: StateSet) StateSet {
        return .{ .set = a.set.unionWith(b.set) };
    }

    pub fn is_exactly(s: StateSet, state: State) bool {
        return s.set.eql(.initOne(state));
    }

    pub fn format(s: StateSet, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("{");
        var it = s.set.iterator();
        var first = true;
        while (it.next()) |state| {
            if (!first) try w.writeAll(", ");
            first = false;
            try w.writeAll(switch (state) {
                .live => "Live",
                .freed => "Freed",
                .moved => "Moved",
                .changed => "Changed",
            });
        }
        try w.writeAll("}");
    }
};

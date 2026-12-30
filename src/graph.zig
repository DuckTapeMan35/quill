const std = @import("std");
const Allocator = std.mem.Allocator;
const Set = std.DynamicBitSetUnmanaged;

// The compiler lays these out: what it knows of each call added to a build
pub fn Many(T: type) type {
    return extern struct {
        ptr: [*]const T,
        len: usize,

        pub fn of(given: []const T) @This() {
            return .{ .ptr = given.ptr, .len = given.len };
        }

        pub fn items(m: @This()) []const T {
            return m.ptr[0..m.len];
        }
    };
}

pub const Text = Many(u8);

pub const Spec = extern struct {
    name: Text,
    path: Text,
    line: usize,
    fails: usize,
    irrevocable: usize,
    size: usize, // of what it returns
    given: usize, // the size of what it's given
    start: ?*const anyopaque,
    effects: Many(Text), // those that keep their order
    uses: Many(Use),
    errors: ?*const Many(Text), // the name of each error, by its code
    function: Text, // by its whole name
    cached: usize, // whether what it does comes only from what it's given
    known: usize, // whether `gives` is all of what it returns
    takes: Many(Piece),
    gives: Many(Piece),
};

// Part of a value a node is given or returns
pub const Piece = extern struct {
    kind: usize,
    at: usize,
    size: usize, // of an item, for text

    pub const plain = 0;
    pub const text = 1;
    pub const file = 2;
    pub const node = 3;
};

// What a call is given that's another node's result, or a resource. A resource with states is listed
// once for each kind it has.
pub const Use = extern struct {
    at: usize, // where it is in what the call is given
    resource: usize,
    changes: usize = 0,
    states: Text = .of(""),
    from: Text = .of(""),
    to: Text = .of(""),
    start: Text = .of(""),
    ends: Many(Text) = .of(&.{}), // none when any state will do

    fn moves(u: Use) bool {
        return !eql(u.from.items(), u.to.items());
    }
};

pub const Node = struct {
    spec: *const Spec,
    given: []align(16) const u8,
    index: usize,
    dir: []const u8 = "", // of the dependency whose build added it
    included: bool = false,
    position: usize = 0,
    after: std.ArrayList(*Node) = .empty, // what waits for it
    before: usize = 0, // how many it waits for
    reaches: Set = .{}, // everything that comes after it, by `index`

    pub fn target(n: *const Node, use: Use) usize {
        return std.mem.readInt(usize, n.given[use.at..][0..@sizeOf(usize)], .native);
    }

    pub fn format(n: *const Node, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("`{s}` ({s}:{d})", .{ n.spec.name.items(), n.spec.path.items(), n.spec.line });
    }
};

// Something nodes share: what's in it goes through states as they run
pub const Resource = struct {
    value: []const u8, // what it holds when the build starts
    memory: []align(16) u8,
    name: []const u8,
    path: []const u8,
    line: usize,

    pub fn format(r: *const Resource, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("the `{s}` ({s}:{d})", .{ r.name, r.path, r.line });
    }
};

pub const Relation = struct {
    kind: enum(u8) { needs, before, apart },
    x: usize,
    y: usize,
};

pub const Goal = struct { name: []const u8, node: usize };

const Edge = struct {
    from: *Node,
    to: *Node,
    why: enum { uses, needs, before, states, last },

    pub fn format(e: Edge, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (e.why) {
            .uses => try w.print("{f} uses {f}", .{ e.to, e.from }),
            .needs => try w.print("{f} needs {f}", .{ e.to, e.from }),
            .before, .last => try w.print("{f} goes before {f}", .{ e.from, e.to }),
            .states => try w.print("{f} goes before {f} by their states", .{ e.from, e.to }),
        }
    }
};

// One kind of states a resource goes through
const Track = struct {
    resource: usize,
    states: []const u8,
    start: []const u8,
    ends: []const Text,

    fn is(t: Track, n: *const Node, u: Use) bool {
        return u.resource != 0 and n.target(u) == t.resource and eql(u.states.items(), t.states);
    }

    fn can_end(t: Track, state: []const u8) bool {
        if (t.ends.len == 0) return true;
        for (t.ends) |e| if (eql(e.items(), state)) return true;
        return false;
    }
};

// A state the resource is in, and who took it there
const Step = struct { state: []const u8, mover: ?*Node };

pub const Plan = struct {
    arena: Allocator,
    nodes: []const *Node,
    resources: []const *Resource,
    relations: []const Relation,
    goals: []const Goal,
    edges: std.ArrayList(Edge) = .empty,
    order: std.ArrayList(*Node) = .empty,
    problems: std.ArrayList([]const u8) = .empty,

    // What runs for `goal`, in `order`, with each node after everything it waits for. When there are
    // `problems`, nothing can.
    pub fn make(p: *Plan, goal: []const u8) Allocator.Error!void {
        for (p.nodes) |n| {
            n.included = false;
            n.after = .empty;
            n.before = 0;
            n.reaches = try .initEmpty(p.arena, p.nodes.len);
        }
        try p.include_goal(goal);
        var tracks: std.ArrayList(Track) = .empty;
        while (p.problems.items.len == 0) {
            p.include_needed();
            tracks = try p.find_tracks();
            if (!try p.include_movers(tracks.items)) break;
        }
        if (p.problems.items.len > 0) return;
        try p.connect(tracks.items);
        if (!try p.sort()) return;
        try p.put_irrevocable_last();
        if (p.problems.items.len > 0 or !try p.sort()) return;
        try p.find_conflicts();
        try p.keep_apart();
    }

    fn report(p: *Plan, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try p.problems.append(p.arena, try std.fmt.allocPrint(p.arena, fmt, args));
    }

    // Without a name, it's the goal called `default`, or everything that can be undone. A dependency's nodes
    // only run for one of these.
    fn include_goal(p: *Plan, goal: []const u8) Allocator.Error!void {
        const name = if (goal.len == 0) "default" else goal;
        var found = false;
        for (p.goals) |g| if (eql(g.name, name)) {
            p.nodes[g.node].included = true;
            found = true;
        };
        if (found) return;
        if (goal.len == 0) {
            for (p.nodes) |n| n.included = n.spec.irrevocable == 0 and n.dir.len == 0;
            return;
        }
        var known: std.ArrayList(u8) = .empty;
        for (p.goals, 0..) |g, i| {
            const said = for (p.goals[0..i]) |earlier| {
                if (eql(earlier.name, g.name)) break true;
            } else false;
            if (!said) try known.print(p.arena, "{s}`{s}`", .{ if (known.items.len > 0) ", " else "", g.name });
        }
        if (known.items.len == 0) return p.report("the build has no goal `{s}`, or any other", .{goal});
        try p.report("the build has no goal `{s}`: it has {s}", .{ goal, known.items });
    }

    fn include_needed(p: *Plan) void {
        var grew = true;
        while (grew) {
            grew = false;
            for (p.nodes) |n| if (n.included) for (n.spec.uses.items()) |u| {
                if (u.resource == 0) grew = include(p.nodes[n.target(u)]) or grew;
            };
            for (p.relations) |r| {
                if (r.kind == .needs and p.nodes[r.x].included) grew = include(p.nodes[r.y]) or grew;
            }
        }
    }

    fn include(n: *Node) bool {
        defer n.included = true;
        return !n.included;
    }

    fn find_tracks(p: *Plan) Allocator.Error!std.ArrayList(Track) {
        var tracks: std.ArrayList(Track) = .empty;
        for (p.nodes) |n| if (n.included) for (n.spec.uses.items()) |u| {
            if (u.states.len == 0) continue;
            const known = for (tracks.items) |t| {
                if (t.is(n, u)) break true;
            } else false;
            if (!known) try tracks.append(p.arena, .{
                .resource = n.target(u),
                .states = u.states.items(),
                .start = u.start.items(),
                .ends = u.ends.items(),
            });
        };
        return tracks;
    }

    // Brings in the nodes that take each resource to the states others need it in, and then to one it
    // can end in. Says whether there were any, since they can need others.
    fn include_movers(p: *Plan, tracks: []const Track) Allocator.Error!bool {
        for (tracks) |t| {
            for (p.nodes) |n| if (n.included) for (n.spec.uses.items()) |u| {
                if (!t.is(n, u)) continue;
                const steps = try p.walk(t) orelse return false;
                const known = for (steps) |s| {
                    if (eql(s.state, u.from.items())) break true;
                } else false;
                if (known) continue;
                if (try p.lead(t, steps[steps.len - 1].state, u.from.items())) return true;
                if (p.problems.items.len == 0) try p.report("{f} needs {f} to be `{s}<{s}>`, and nothing takes it there", .{
                    n, p.resources[t.resource], t.states, u.from.items(),
                });
                return false;
            };
        }
        for (tracks) |t| {
            const steps = try p.walk(t) orelse return false;
            const last = steps[steps.len - 1].state;
            if (t.can_end(last)) continue;
            if (try p.lead(t, last, null)) return true;
            if (p.problems.items.len == 0) try p.report("the build would leave {f} `{s}<{s}>`, which it can't end in", .{
                p.resources[t.resource], t.states, last,
            });
            return false;
        }
        return false;
    }

    // The states the nodes in the build take a resource through
    fn walk(p: *Plan, t: Track) Allocator.Error!?[]const Step {
        var steps: std.ArrayList(Step) = .empty;
        try steps.append(p.arena, .{ .state = t.start, .mover = null });
        while (true) {
            const state = steps.items[steps.items.len - 1].state;
            var next: ?Step = null;
            for (p.nodes) |n| if (n.included) for (n.spec.uses.items()) |u| {
                if (!t.is(n, u) or !u.moves() or !eql(u.from.items(), state)) continue;
                const done = for (steps.items) |s| {
                    if (s.mover == n) break true;
                } else false;
                if (done) continue;
                if (next) |other| {
                    try p.report("{f} and {f} both take {f} from `{s}<{s}>`, and it can only leave it once", .{
                        other.mover.?, n, p.resources[t.resource], t.states, state,
                    });
                    return null;
                }
                next = .{ .state = u.to.items(), .mover = n };
            };
            try steps.append(p.arena, next orelse return steps.items);
        }
    }

    // Brings in the fewest nodes that take a resource from one state to another, or to one it can end in
    fn lead(p: *Plan, t: Track, from: []const u8, to: ?[]const u8) Allocator.Error!bool {
        const Seen = struct { state: []const u8, previous: usize };
        var seen: std.ArrayList(Seen) = .empty;
        try seen.append(p.arena, .{ .state = from, .previous = 0 });
        var i: usize = 0;
        const found = while (i < seen.items.len) : (i += 1) {
            const state = seen.items[i].state;
            if (if (to) |x| eql(state, x) else t.can_end(state)) break i;
            for (p.nodes) |n| if (!n.included) for (n.spec.uses.items()) |u| {
                if (!t.is(n, u) or !u.moves() or !eql(u.from.items(), state)) continue;
                const known = for (seen.items) |s| {
                    if (eql(s.state, u.to.items())) break true;
                } else false;
                if (!known) try seen.append(p.arena, .{ .state = u.to.items(), .previous = i });
            };
        } else return false;
        i = found;
        while (i != 0) : (i = seen.items[i].previous) {
            const before = seen.items[seen.items[i].previous].state;
            var mover: ?*Node = null;
            for (p.nodes) |n| if (!n.included) for (n.spec.uses.items()) |u| {
                if (!t.is(n, u) or !eql(u.from.items(), before) or !eql(u.to.items(), seen.items[i].state)) continue;
                if (mover) |other| {
                    try p.report("{f} and {f} both take {f} from `{s}<{s}>` to `{s}<{s}>`: say which with `b.needs`", .{
                        other, n, p.resources[t.resource], t.states, before, t.states, seen.items[i].state,
                    });
                    return false;
                }
                mover = n;
            };
            mover.?.included = true;
        }
        return true;
    }

    fn connect(p: *Plan, tracks: []const Track) Allocator.Error!void {
        for (p.nodes) |n| if (n.included) for (n.spec.uses.items()) |u| {
            if (u.resource == 0) try p.edge(p.nodes[n.target(u)], n, .uses);
        };
        for (p.relations) |r| {
            const x = p.nodes[r.x];
            const y = p.nodes[r.y];
            if (!x.included or !y.included) continue;
            switch (r.kind) {
                .needs => try p.edge(y, x, .needs),
                .before => try p.edge(x, y, .before),
                .apart => {},
            }
        }
        for (tracks) |t| {
            const steps = (try p.walk(t)).?;
            for (steps[1..], 0..) |s, i| if (steps[i].mover) |m| try p.edge(m, s.mover.?, .states);
            for (p.nodes) |n| if (n.included) for (n.spec.uses.items()) |u| {
                if (!t.is(n, u) or u.moves()) continue;
                // The first time it's in that state
                const at = for (steps, 0..) |s, i| {
                    if (eql(s.state, u.from.items())) break i;
                } else unreachable;
                if (steps[at].mover) |m| try p.edge(m, n, .states);
                if (at + 1 < steps.len) try p.edge(n, steps[at + 1].mover.?, .states);
            };
        }
    }

    fn edge(p: *Plan, from: *Node, to: *Node, why: @FieldType(Edge, "why")) Allocator.Error!void {
        for (from.after.items) |n| if (n == to) return;
        try from.after.append(p.arena, to);
        to.before += 1;
        try p.edges.append(p.arena, .{ .from = from, .to = to, .why = why });
    }

    // Of the nodes that can go next, the one added first does
    fn sort(p: *Plan) Allocator.Error!bool {
        p.order.clearRetainingCapacity();
        const left = try p.arena.alloc(usize, p.nodes.len);
        var count: usize = 0;
        for (p.nodes, left) |n, *l| {
            l.* = n.before;
            if (n.included) count += 1;
        }
        const placed = try p.arena.alloc(bool, p.nodes.len);
        @memset(placed, false);
        while (p.order.items.len < count) {
            const next = for (p.nodes) |n| {
                if (n.included and !placed[n.index] and left[n.index] == 0) break n;
            } else {
                try p.report_circle(placed);
                return false;
            };
            placed[next.index] = true;
            next.position = p.order.items.len;
            try p.order.append(p.arena, next);
            for (next.after.items) |n| left[n.index] -= 1;
        }
        var i = count;
        while (i > 0) {
            i -= 1;
            const n = p.order.items[i];
            n.reaches.unsetAll();
            for (n.after.items) |m| {
                n.reaches.set(m.index);
                n.reaches.setUnion(m.reaches);
            }
        }
        return true;
    }

    // Everything left waits for something left, so going back from any of them comes round
    fn report_circle(p: *Plan, placed: []const bool) Allocator.Error!void {
        const back = try p.arena.alloc(?Edge, p.nodes.len);
        @memset(back, null);
        for (p.edges.items) |e| {
            if (!placed[e.from.index] and !placed[e.to.index] and back[e.to.index] == null) back[e.to.index] = e;
        }
        const seen = try p.arena.alloc(bool, p.nodes.len);
        @memset(seen, false);
        var at = for (p.nodes) |n| {
            if (n.included and !placed[n.index]) break n;
        } else unreachable;
        while (!seen[at.index]) {
            seen[at.index] = true;
            at = back[at.index].?.from;
        }
        var said: std.ArrayList(u8) = .empty;
        const first = at;
        while (true) {
            const e = back[at.index].?;
            try said.print(p.arena, "{s}{f}", .{ if (said.items.len > 0) ", " else "", e });
            at = e.from;
            if (at == first) break;
        }
        try p.report("no node can go first: {s}", .{said.items});
    }

    // Nothing can go wrong after what can't be undone, unless it's that itself
    fn put_irrevocable_last(p: *Plan) Allocator.Error!void {
        for (p.order.items) |n| {
            if (n.spec.irrevocable != 0) continue;
            const done = for (p.order.items) |m| {
                if (m.spec.irrevocable != 0 and m.reaches.isSet(n.index)) break m;
            } else null;
            if (done) |m| {
                if (n.spec.fails != 0) try p.report(
                    "{f} can fail after {f}, which can't be undone: a node after one that says `$` says it too, or can't fail",
                    .{ n, m },
                );
                continue;
            }
            for (p.order.items) |m| if (m.spec.irrevocable != 0) try p.edge(n, m, .last);
        }
    }

    // What two nodes would do in either order isn't left to chance
    fn find_conflicts(p: *Plan) Allocator.Error!void {
        for (p.order.items, 0..) |x, i| for (p.order.items[i + 1 ..]) |y| {
            if (x.reaches.isSet(y.index) or p.are_apart(x, y)) continue;
            const both = shared_effect(x, y) orelse {
                const r = p.shared_resource(x, y) orelse continue;
                try p.report("{f} and {f} share {f}, and one of them changes it: " ++ choose, .{ x, y, r });
                break;
            };
            try p.report("{f} and {f} both do `{s}`: " ++ choose, .{ x, y, both });
            break;
        };
    }

    const choose = "say which goes first with `b.before` or `b.needs`, or `b.apart` if it doesn't matter";

    fn are_apart(p: *Plan, x: *const Node, y: *const Node) bool {
        for (p.relations) |r| {
            if (r.kind != .apart) continue;
            if (r.x == x.index and r.y == y.index or r.x == y.index and r.y == x.index) return true;
        }
        return false;
    }

    fn shared_effect(x: *const Node, y: *const Node) ?[]const u8 {
        for (x.spec.effects.items()) |a| for (y.spec.effects.items()) |b| {
            if (eql(a.items(), b.items())) return a.items();
        };
        return null;
    }

    fn shared_resource(p: *Plan, x: *const Node, y: *const Node) ?*Resource {
        for (x.spec.uses.items()) |a| for (y.spec.uses.items()) |b| {
            if (a.resource == 0 or b.resource == 0 or a.changes + b.changes == 0) continue;
            if (x.target(a) == y.target(b)) return p.resources[x.target(a)];
        };
        return null;
    }

    // Whichever comes first in `order` goes first, so a build does the same each time
    fn keep_apart(p: *Plan) Allocator.Error!void {
        for (p.relations) |r| {
            if (r.kind != .apart or r.x == r.y) continue;
            const x = p.nodes[r.x];
            const y = p.nodes[r.y];
            if (!x.included or !y.included) continue;
            const first, const second = if (x.position < y.position) .{ x, y } else .{ y, x };
            if (first.reaches.isSet(second.index)) continue;
            try p.edge(first, second, .before);
            for (p.order.items) |n| if (n == first or n.reaches.isSet(first.index)) {
                n.reaches.set(second.index);
                n.reaches.setUnion(second.reaches);
            };
        }
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

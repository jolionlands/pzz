//! The session tree: the branch structure of the sessions of a directory and
//! the fold state the tree overlay keeps while it is open.
//!
//! The tree is a forest. Every session that was forked from another one is a
//! child of it, and the parent comes from the fork parent the session log
//! carries, so the tree can be rebuilt from the session files alone.
const std = @import("std");

/// One node of the tree, in display order.
pub const Node = struct {
    /// The session id of the node.
    sid: []const u8,
    /// The depth of the node: 0 is a root, 1 a fork of it, and so on.
    depth: u8,
};

/// The session ids whose children the tree hides.
///
/// A folded node keeps its place in the tree; only the subtree under it is
/// hidden. The state belongs to one tree overlay, so it is made with the
/// overlay and freed with it.
pub const FoldState = struct {
    map: std.StringHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *FoldState, alloc: std.mem.Allocator) void {
        var it = self.map.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        self.map.deinit(alloc);
        self.* = undefined;
    }

    /// Hide the subtree under `sid`.
    pub fn fold(self: *FoldState, alloc: std.mem.Allocator, sid: []const u8) !void {
        const gop = try self.map.getOrPut(alloc, sid);
        if (gop.found_existing) return;
        gop.key_ptr.* = try alloc.dupe(u8, sid);
    }

    /// Show the subtree under `sid` again.
    pub fn unfold(self: *FoldState, alloc: std.mem.Allocator, sid: []const u8) void {
        if (self.map.fetchRemove(sid)) |kv| alloc.free(kv.key);
    }

    /// True when the subtree under `sid` is hidden.
    pub fn isFolded(self: *const FoldState, sid: []const u8) bool {
        return self.map.contains(sid);
    }
};

/// The nodes to show: the ones that are not inside a folded subtree.
///
/// The nodes are in display order (the roots first, every root's children
/// depth first), so a subtree is a run of nodes that are deeper than the
/// node it hangs under.
pub fn visibleNodes(alloc: std.mem.Allocator, nodes: []const Node, folded: *const FoldState) ![]Node {
    var out = std.ArrayList(Node).empty;
    errdefer out.deinit(alloc);
    var hidden_depth: ?u8 = null;
    for (nodes) |n| {
        if (hidden_depth) |d| {
            // The nodes under the folded node are hidden. The first node that
            // is not deeper than the folded one ends the hidden run.
            if (n.depth > d) continue;
            hidden_depth = null;
        }
        try out.append(alloc, n);
        if (folded.isFolded(n.sid)) hidden_depth = n.depth;
    }
    return out.toOwnedSlice(alloc);
}

/// True when the node at `idx` has a child under it.
pub fn hasChild(nodes: []const Node, idx: usize) bool {
    if (idx + 1 >= nodes.len) return false;
    return nodes[idx + 1].depth > nodes[idx].depth;
}

test "fold state hides the subtree under a node" {
    const alloc = std.testing.allocator;
    const nodes = [_]Node{
        .{ .sid = "a", .depth = 0 },
        .{ .sid = "b", .depth = 1 },
        .{ .sid = "c", .depth = 2 },
        .{ .sid = "d", .depth = 1 },
        .{ .sid = "e", .depth = 0 },
    };

    var folded = FoldState{};
    defer folded.deinit(alloc);

    // Nothing is folded: every node shows.
    {
        const vis = try visibleNodes(alloc, &nodes, &folded);
        defer alloc.free(vis);
        try std.testing.expectEqual(@as(usize, 5), vis.len);
    }

    // Folding the root hides everything under it.
    try folded.fold(alloc, "a");
    try std.testing.expect(folded.isFolded("a"));
    {
        const vis = try visibleNodes(alloc, &nodes, &folded);
        defer alloc.free(vis);
        try std.testing.expectEqual(@as(usize, 2), vis.len);
        try std.testing.expectEqualStrings("a", vis[0].sid);
        try std.testing.expectEqualStrings("e", vis[1].sid);
    }

    // Unfolding shows it again.
    folded.unfold(alloc, "a");
    try std.testing.expect(!folded.isFolded("a"));
    {
        const vis = try visibleNodes(alloc, &nodes, &folded);
        defer alloc.free(vis);
        try std.testing.expectEqual(@as(usize, 5), vis.len);
    }
}

test "fold state hides only the subtree of the folded node" {
    const alloc = std.testing.allocator;
    const nodes = [_]Node{
        .{ .sid = "a", .depth = 0 },
        .{ .sid = "b", .depth = 1 },
        .{ .sid = "c", .depth = 2 },
        .{ .sid = "d", .depth = 1 },
    };

    var folded = FoldState{};
    defer folded.deinit(alloc);
    try folded.fold(alloc, "b");

    const vis = try visibleNodes(alloc, &nodes, &folded);
    defer alloc.free(vis);

    try std.testing.expectEqual(@as(usize, 3), vis.len);
    try std.testing.expectEqualStrings("a", vis[0].sid);
    try std.testing.expectEqualStrings("b", vis[1].sid);
    try std.testing.expectEqualStrings("d", vis[2].sid);
}

test "hasChild tells a branch node from a leaf" {
    const nodes = [_]Node{
        .{ .sid = "a", .depth = 0 },
        .{ .sid = "b", .depth = 1 },
        .{ .sid = "c", .depth = 0 },
    };
    try std.testing.expect(hasChild(&nodes, 0));
    try std.testing.expect(!hasChild(&nodes, 1));
    try std.testing.expect(!hasChild(&nodes, 2));
    try std.testing.expect(!hasChild(&nodes, 3));
}

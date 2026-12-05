//! Graph algorithms, called as procedures: `CALL algo.pageRank({...}) YIELD
//! node, score`.
//!
//! No projection: an algorithm reads the graph where it is stored, inside
//! the query's read transaction, so it sees one stable snapshot and never
//! blocks the writer. What it keeps in memory is a few arrays with one slot
//! per node (here: ids, out-degrees and two score arrays), never a copy of
//! the relationships.

const std = @import("std");
const NodeId = @import("../storage/graph.zig").NodeId;
const Value = @import("../value.zig").Value;

const Executor = @import("Executor.zig");
const ExecutionError = Executor.ExecutionError;
const procedures = @import("procedures.zig");
const Emit = procedures.Emit;

/// What `algo.pageRank` takes: the nodes and relationships it looks at, and
/// how long it iterates.
const PageRankOptions = struct {
    /// Only nodes with this label take part; null: every node.
    label: ?[]const u8 = null,
    /// Only relationships of this type count; null: every type.
    edge_type: ?[]const u8 = null,
    iterations: usize = 20,
    damping: f64 = 0.85,
};

/// `algo.pageRank({label, type, iterations, damping})`: the PageRank of
/// each node that takes part, in node-id order. The scores add up to 1; a
/// node without outgoing relationships shares its score among all nodes.
pub fn pageRank(executor: *Executor, arguments: []const Value, emit: Emit) ExecutionError!void {
    const options = try pageRankOptions(executor, arguments);
    const nodes = try participants(executor, options.label);
    if (nodes.ids.len == 0) return;
    const count = nodes.ids.len;
    const count_float: f64 = @floatFromInt(count);

    // One scan of the relationships: each node's out-degree among the nodes that take part.
    const out_degree = try executor.allocator.alloc(u32, count);
    @memset(out_degree, 0);
    for (nodes.ids, out_degree) |id, *degree| {
        var edges = try outgoing(executor, id, options.edge_type);
        defer edges.deinit();
        while (try edges.next()) |edge| {
            if (nodes.index.contains(edge.neighbour)) degree.* += 1;
        }
    }

    var scores = try executor.allocator.alloc(f64, count);
    var next = try executor.allocator.alloc(f64, count);
    @memset(scores, 1.0 / count_float);

    const damping = options.damping;
    for (0..options.iterations) |_| {
        var dangling: f64 = 0;
        for (scores, out_degree) |score, degree| {
            if (degree == 0) dangling += score;
        }
        @memset(next, (1.0 - damping) / count_float + damping * dangling / count_float);
        for (nodes.ids, scores, out_degree) |id, score, degree| {
            if (degree == 0) continue;
            const share = damping * score / @as(f64, @floatFromInt(degree));
            var edges = try outgoing(executor, id, options.edge_type);
            defer edges.deinit();
            while (try edges.next()) |edge| {
                if (nodes.index.get(edge.neighbour)) |position| next[position] += share;
            }
        }
        std.mem.swap([]f64, &scores, &next);
    }

    for (nodes.ids, scores) |id, score| try emit.row(emit.context, &.{ .{ .node = id }, .{ .float = score } });
}

/// `algo.weaklyConnectedComponents({label, type})`: the component of each
/// node that takes part, in node-id order. Relationships count in both
/// directions. `component` is the smallest node id in the node's component.
pub fn weaklyConnectedComponents(executor: *Executor, arguments: []const Value, emit: Emit) ExecutionError!void {
    var label: ?[]const u8 = null;
    var edge_type: ?[]const u8 = null;
    if (arguments.len > 0) {
        if (arguments[0] != .map) {
            executor.fail(.type_mismatch, "algo.weaklyConnectedComponents() takes its options as a map: {{label, type}}", .{});
            return error.TypeMismatch;
        }
        for (arguments[0].map) |option| {
            if (std.mem.eql(u8, option.key, "label")) {
                label = try stringOption(executor, option);
            } else if (std.mem.eql(u8, option.key, "type")) {
                edge_type = try stringOption(executor, option);
            } else {
                executor.fail(.invalid_expression, "unknown option '{s}' (expected label, type)", .{option.key});
                return error.InvalidExpression;
            }
        }
    }
    const nodes = try participants(executor, label);
    if (nodes.ids.len == 0) return;

    // Union-find over positions. Every relationship shows up once as an
    // outgoing one, so scanning those joins both ends. The smaller position
    // (= smaller id, as positions follow ascending ids) always becomes the root.
    const parent = try executor.allocator.alloc(u32, nodes.ids.len);
    for (parent, 0..) |*slot, position| slot.* = @intCast(position);
    for (nodes.ids, 0..) |id, position| {
        var edges = try outgoing(executor, id, edge_type);
        defer edges.deinit();
        while (try edges.next()) |edge| {
            const other = nodes.index.get(edge.neighbour) orelse continue;
            const root_a = findRoot(parent, @intCast(position));
            const root_b = findRoot(parent, other);
            if (root_a < root_b) parent[root_b] = root_a else if (root_b < root_a) parent[root_a] = root_b;
        }
    }

    for (nodes.ids, 0..) |id, position| {
        const root = findRoot(parent, @intCast(position));
        try emit.row(emit.context, &.{ .{ .node = id }, .{ .int = @intCast(nodes.ids[root]) } });
    }
}

/// The root of `position`'s tree, halving the path on the way.
fn findRoot(parent: []u32, start: u32) u32 {
    var position = start;
    while (parent[position] != position) {
        parent[position] = parent[parent[position]];
        position = parent[position];
    }
    return position;
}

/// The nodes an algorithm looks at, in ascending id order, and where each is.
const Participants = struct {
    ids: []const NodeId,
    index: std.AutoHashMapUnmanaged(NodeId, u32),
};

fn participants(executor: *Executor, label: ?[]const u8) ExecutionError!Participants {
    var ids = std.ArrayList(NodeId).empty;
    var iterator = if (label) |name| try executor.graph.nodesWithLabel(name) else try executor.graph.allNodes();
    defer iterator.deinit();
    while (try iterator.next()) |id| try ids.append(executor.allocator, id);
    var index = std.AutoHashMapUnmanaged(NodeId, u32).empty;
    try index.ensureTotalCapacity(executor.allocator, @intCast(ids.items.len));
    for (ids.items, 0..) |id, position| index.putAssumeCapacity(id, @intCast(position));
    return .{ .ids = ids.items, .index = index };
}

fn outgoing(executor: *Executor, id: NodeId, edge_type: ?[]const u8) !@import("../storage/graph.zig").EdgeKeyIterator {
    return if (edge_type) |name| executor.graph.edgesOfType(id, .out, name) else executor.graph.edgesOf(id, .out);
}

fn pageRankOptions(executor: *Executor, arguments: []const Value) ExecutionError!PageRankOptions {
    var options = PageRankOptions{};
    if (arguments.len == 0) return options;
    if (arguments[0] != .map) {
        executor.fail(.type_mismatch, "algo.pageRank() takes its options as a map: {{label, type, iterations, damping}}", .{});
        return error.TypeMismatch;
    }
    for (arguments[0].map) |option| {
        if (std.mem.eql(u8, option.key, "label")) {
            options.label = try stringOption(executor, option);
        } else if (std.mem.eql(u8, option.key, "type")) {
            options.edge_type = try stringOption(executor, option);
        } else if (std.mem.eql(u8, option.key, "iterations")) {
            if (option.value != .int or option.value.int < 1) {
                executor.fail(.invalid_expression, "the option 'iterations' must be an integer of at least 1", .{});
                return error.InvalidExpression;
            }
            options.iterations = @intCast(option.value.int);
        } else if (std.mem.eql(u8, option.key, "damping")) {
            const damping: f64 = switch (option.value) {
                .float => |x| x,
                .int => |n| @floatFromInt(n),
                else => -1,
            };
            if (!(damping >= 0 and damping < 1)) {
                executor.fail(.invalid_expression, "the option 'damping' must be a number from 0 up to, not including, 1", .{});
                return error.InvalidExpression;
            }
            options.damping = damping;
        } else {
            executor.fail(.invalid_expression, "unknown option '{s}' (expected label, type, iterations, damping)", .{option.key});
            return error.InvalidExpression;
        }
    }
    return options;
}

fn stringOption(executor: *Executor, option: anytype) ExecutionError![]const u8 {
    if (option.value != .string) {
        executor.fail(.invalid_expression, "the option '{s}' must be a string", .{option.key});
        return error.InvalidExpression;
    }
    return option.value.string;
}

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
const Relationship = @import("../value.zig").Relationship;
const Direction = @import("../storage/graph.zig").Direction;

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

/// `algo.degree({label, type, direction})`: how many relationships touch
/// each node that takes part, in node-id order. A relationship counts only
/// when its other end takes part too. `direction` is `'out'` (default),
/// `'in'` or `'both'`; with `'both'` a loop counts twice.
pub fn nodeDegree(executor: *Executor, arguments: []const Value, emit: Emit) ExecutionError!void {
    var label: ?[]const u8 = null;
    var edge_type: ?[]const u8 = null;
    var count_out = true;
    var count_in = false;
    if (arguments.len > 0) {
        if (arguments[0] != .map) {
            executor.fail(.type_mismatch, "algo.degree() takes its options as a map: {{label, type, direction}}", .{});
            return error.TypeMismatch;
        }
        for (arguments[0].map) |option| {
            if (std.mem.eql(u8, option.key, "label")) {
                label = try stringOption(executor, option);
            } else if (std.mem.eql(u8, option.key, "type")) {
                edge_type = try stringOption(executor, option);
            } else if (std.mem.eql(u8, option.key, "direction")) {
                const name = try stringOption(executor, option);
                if (std.mem.eql(u8, name, "out")) {
                    count_out = true;
                    count_in = false;
                } else if (std.mem.eql(u8, name, "in")) {
                    count_out = false;
                    count_in = true;
                } else if (std.mem.eql(u8, name, "both")) {
                    count_out = true;
                    count_in = true;
                } else {
                    executor.fail(.invalid_expression, "the option 'direction' must be 'out', 'in' or 'both'", .{});
                    return error.InvalidExpression;
                }
            } else {
                executor.fail(.invalid_expression, "unknown option '{s}' (expected label, type, direction)", .{option.key});
                return error.InvalidExpression;
            }
        }
    }
    const nodes = try participants(executor, label);
    const directions = [_]struct { enabled: bool, direction: Direction }{
        .{ .enabled = count_out, .direction = .out },
        .{ .enabled = count_in, .direction = .in },
    };
    for (nodes.ids) |id| {
        var total: i64 = 0;
        for (directions) |step| {
            if (!step.enabled) continue;
            var edges = if (edge_type) |name| try executor.graph.edgesOfType(id, step.direction, name) else try executor.graph.edgesOf(id, step.direction);
            defer edges.deinit();
            while (try edges.next()) |edge| {
                if (nodes.index.contains(edge.neighbour)) total += 1;
            }
        }
        try emit.row(emit.context, &.{ .{ .node = id }, .{ .int = total } });
    }
}

const DijkstraOptions = struct {
    source: NodeId,
    target: ?NodeId = null,
    /// Relationship property holding each relationship's cost; null: every relationship costs 1.
    weight: ?[]const u8 = null,
    label: ?[]const u8 = null,
    edge_type: ?[]const u8 = null,
    /// Which ends of a relationship the search may cross, from the node it stands on.
    follow_out: bool = true,
    follow_in: bool = false,
};

const QueueEntry = struct { distance: f64, position: u32 };

fn nearestFirst(_: void, a: QueueEntry, b: QueueEntry) std.math.Order {
    return std.math.order(a.distance, b.distance);
}

/// How a node was reached, to rebuild the path to it.
const Step = struct {
    from: u32,
    relationship: Relationship,
};

/// `algo.dijkstra({source, target, weight, label, type, direction})`: the
/// cheapest distance from `source` to each node it reaches, in node-id order,
/// or, with `target`, one row for that node (nothing if it cannot be
/// reached) with the path as well. Without `weight` every relationship
/// costs 1 and `distance` is an integer; with it, a float.
pub fn dijkstra(executor: *Executor, arguments: []const Value, emit: Emit) ExecutionError!void {
    const options = try dijkstraOptions(executor, arguments);
    const nodes = try participants(executor, options.label);
    const source_position = nodes.index.get(options.source) orelse return;
    const target_position: ?u32 = if (options.target) |target| (nodes.index.get(target) orelse return) else null;
    const count = nodes.ids.len;

    const distance = try executor.allocator.alloc(f64, count);
    @memset(distance, std.math.inf(f64));
    const settled = try executor.allocator.alloc(bool, count);
    @memset(settled, false);
    // Only a search for a path needs to remember how each node was reached.
    const steps: []?Step = if (target_position != null) try executor.allocator.alloc(?Step, count) else &.{};
    @memset(steps, null);

    var queue = std.PriorityQueue(QueueEntry, void, nearestFirst).empty;
    distance[source_position] = 0;
    try queue.push(executor.allocator, .{ .distance = 0, .position = source_position });
    while (queue.pop()) |entry| {
        if (settled[entry.position]) continue;
        settled[entry.position] = true;
        if (target_position == entry.position) break;
        const id = nodes.ids[entry.position];
        const directions = [_]struct { enabled: bool, direction: Direction }{
            .{ .enabled = options.follow_out, .direction = .out },
            .{ .enabled = options.follow_in, .direction = .in },
        };
        for (directions) |step| {
            if (!step.enabled) continue;
            var edges = if (options.edge_type) |name| try executor.graph.edgesOfType(id, step.direction, name) else try executor.graph.edgesOf(id, step.direction);
            defer edges.deinit();
            while (try edges.next()) |edge| {
                const other = nodes.index.get(edge.neighbour) orelse continue;
                if (settled[other]) continue;
                const cost = try relationshipCost(executor, edge.relationship, options.weight);
                const candidate = entry.distance + cost;
                if (candidate >= distance[other]) continue;
                distance[other] = candidate;
                if (target_position != null) {
                    const forward = step.direction == .out;
                    steps[other] = .{ .from = entry.position, .relationship = .{
                        .id = edge.relationship,
                        .src = if (forward) id else edge.neighbour,
                        .dst = if (forward) edge.neighbour else id,
                        .edge_type = try executor.allocator.dupe(u8, edge.edge_type),
                    } };
                }
                try queue.push(executor.allocator, .{ .distance = candidate, .position = other });
            }
        }
    }

    if (target_position) |position| {
        if (!settled[position]) return;
        var path_nodes = std.ArrayList(u64).empty;
        var path_relationships = std.ArrayList(Relationship).empty;
        var at = position;
        try path_nodes.append(executor.allocator, nodes.ids[at]);
        while (steps[at]) |step| {
            try path_relationships.append(executor.allocator, step.relationship);
            at = step.from;
            try path_nodes.append(executor.allocator, nodes.ids[at]);
        }
        std.mem.reverse(u64, path_nodes.items);
        std.mem.reverse(Relationship, path_relationships.items);
        try emit.row(emit.context, &.{
            .{ .node = nodes.ids[position] },
            distanceValue(distance[position], options.weight),
            .{ .path = .{ .nodes = path_nodes.items, .relationships = path_relationships.items } },
        });
        return;
    }
    for (nodes.ids, distance, settled) |id, reached, done| {
        if (!done) continue;
        try emit.row(emit.context, &.{ .{ .node = id }, distanceValue(reached, options.weight), .null });
    }
}

fn distanceValue(distance: f64, weight: ?[]const u8) Value {
    return if (weight == null) .{ .int = @intFromFloat(distance) } else .{ .float = distance };
}

fn relationshipCost(executor: *Executor, relationship: u64, weight: ?[]const u8) ExecutionError!f64 {
    const name = weight orelse return 1;
    const value = (try executor.graph.getEdgeProperty(relationship, name, executor.allocator)) orelse {
        executor.fail(.invalid_expression, "relationship {d} has no property '{s}' to use as its weight", .{ relationship, name });
        return error.InvalidExpression;
    };
    const cost: f64 = switch (value) {
        .int => |n| @floatFromInt(n),
        .float => |x| x,
        else => {
            executor.fail(.type_mismatch, "the weight '{s}' of relationship {d} must be a number", .{ name, relationship });
            return error.TypeMismatch;
        },
    };
    if (!(cost >= 0) or std.math.isInf(cost)) {
        executor.fail(.invalid_expression, "the weight '{s}' of relationship {d} must be a finite number, not negative", .{ name, relationship });
        return error.InvalidExpression;
    }
    return cost;
}

fn dijkstraOptions(executor: *Executor, arguments: []const Value) ExecutionError!DijkstraOptions {
    if (arguments.len == 0 or arguments[0] != .map) {
        executor.fail(.type_mismatch, "algo.dijkstra() takes its options as a map: {{source, target, weight, label, type, direction}}", .{});
        return error.TypeMismatch;
    }
    var source: ?NodeId = null;
    var options = DijkstraOptions{ .source = 0 };
    for (arguments[0].map) |option| {
        if (std.mem.eql(u8, option.key, "source") or std.mem.eql(u8, option.key, "target")) {
            if (option.value != .node) {
                executor.fail(.type_mismatch, "the option '{s}' must be a node", .{option.key});
                return error.TypeMismatch;
            }
            if (option.key[0] == 's') source = option.value.node else options.target = option.value.node;
        } else if (std.mem.eql(u8, option.key, "weight")) {
            options.weight = try stringOption(executor, option);
        } else if (std.mem.eql(u8, option.key, "label")) {
            options.label = try stringOption(executor, option);
        } else if (std.mem.eql(u8, option.key, "type")) {
            options.edge_type = try stringOption(executor, option);
        } else if (std.mem.eql(u8, option.key, "direction")) {
            const name = try stringOption(executor, option);
            if (std.mem.eql(u8, name, "out")) {
                options.follow_out = true;
                options.follow_in = false;
            } else if (std.mem.eql(u8, name, "in")) {
                options.follow_out = false;
                options.follow_in = true;
            } else if (std.mem.eql(u8, name, "both")) {
                options.follow_out = true;
                options.follow_in = true;
            } else {
                executor.fail(.invalid_expression, "the option 'direction' must be 'out', 'in' or 'both'", .{});
                return error.InvalidExpression;
            }
        } else {
            executor.fail(.invalid_expression, "unknown option '{s}' (expected source, target, weight, label, type, direction)", .{option.key});
            return error.InvalidExpression;
        }
    }
    options.source = source orelse {
        executor.fail(.invalid_expression, "algo.dijkstra() needs the option 'source', a node", .{});
        return error.InvalidExpression;
    };
    return options;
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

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
const integerId = @import("functions.zig").integerId;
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
    // Working memory of this call only: a CALL run once per input row must
    // not pile up in the query's arena.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const allocator = scratch.allocator();
    const nodes = try participants(executor, allocator, options.label);
    if (nodes.ids.len == 0) return;
    const count = nodes.ids.len;
    const count_float: f64 = @floatFromInt(count);

    // One scan of the relationships, kept in memory for every iteration:
    // each node's targets among the nodes that take part, by position.
    const offsets = try allocator.alloc(u32, count + 1);
    var targets = std.ArrayList(u32).empty;
    for (nodes.ids, 0..) |id, position| {
        offsets[position] = @intCast(targets.items.len);
        var edges = try outgoing(executor, id, options.edge_type);
        defer edges.deinit();
        while (try edges.next()) |edge| {
            if (nodes.index.get(edge.neighbour)) |target| try targets.append(allocator, target);
        }
    }
    offsets[count] = @intCast(targets.items.len);

    var scores = try allocator.alloc(f64, count);
    var next = try allocator.alloc(f64, count);
    @memset(scores, 1.0 / count_float);

    const damping = options.damping;
    for (0..options.iterations) |_| {
        var dangling: f64 = 0;
        for (scores, 0..) |score, position| {
            if (offsets[position] == offsets[position + 1]) dangling += score;
        }
        @memset(next, (1.0 - damping) / count_float + damping * dangling / count_float);
        for (scores, 0..) |score, position| {
            const out = targets.items[offsets[position]..offsets[position + 1]];
            if (out.len == 0) continue;
            const share = damping * score / @as(f64, @floatFromInt(out.len));
            for (out) |target| next[target] += share;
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
    // Working memory of this call only: a CALL run once per input row must
    // not pile up in the query's arena.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const nodes = try participants(executor, scratch.allocator(), label);
    if (nodes.ids.len == 0) return;

    // Union-find over positions. Every relationship shows up once as an
    // outgoing one, so scanning those joins both ends. The smaller position
    // (= smaller id, as positions follow ascending ids) always becomes the root.
    const parent = try scratch.allocator().alloc(u32, nodes.ids.len);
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
        try emit.row(emit.context, &.{ .{ .node = id }, .{ .int = try integerId(executor, nodes.ids[root]) } });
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
    // Working memory of this call only: a CALL run once per input row must
    // not pile up in the query's arena.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const nodes = try participants(executor, scratch.allocator(), label);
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

const QueueEntry = struct { distance: f64, node: NodeId };

/// Nearest first; among equals the smaller id, so the order does not depend
/// on how the queue happens to hold them.
fn nearestFirst(_: void, a: QueueEntry, b: QueueEntry) std.math.Order {
    const by_distance = std.math.order(a.distance, b.distance);
    return if (by_distance == .eq) std.math.order(a.node, b.node) else by_distance;
}

/// How a node was reached, to rebuild the path to it.
const Step = struct {
    from: NodeId,
    relationship: Relationship,
};

/// What a search knows about a node it has come across.
const Reached = struct {
    distance: f64,
    settled: bool = false,
    /// Set only by a search for a path, which has to rebuild it.
    step: ?Step = null,
};

/// `algo.dijkstra({source, target, weight, label, type, direction})`: the
/// cheapest distance from `source` to each node it reaches, in node-id order,
/// or, with `target`, one row for that node (nothing if it cannot be
/// reached) with the path as well. Without `weight` every relationship
/// costs 1 and `distance` is an integer; with it, a float.
///
/// The cost grows with the nodes the search reaches, not with the nodes in
/// the graph: it keeps a record only for each node it comes across. Every
/// relationship it looks at has its weight checked, so a negative one is an
/// error; one the search never reaches (it stops when the target is
/// settled) is not looked at.
pub fn dijkstra(executor: *Executor, arguments: []const Value, emit: Emit) ExecutionError!void {
    const options = try dijkstraOptions(executor, arguments);
    // The search state lives only for this call: a query that runs it once
    // per row does not keep every search's state until it ends. Only the
    // path it emits is copied to the query's allocator.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const allocator = scratch.allocator();
    if (!try takesPart(executor, options.source, options.label)) return;
    if (options.target) |target| {
        if (!try takesPart(executor, target, options.label)) return;
    }

    // `null` marks a node the label leaves out, so it is asked only once.
    var seen = std.AutoHashMapUnmanaged(NodeId, ?Reached).empty;
    var queue = std.PriorityQueue(QueueEntry, void, nearestFirst).empty;
    try seen.put(allocator, options.source, .{ .distance = 0 });
    try queue.push(allocator, .{ .distance = 0, .node = options.source });
    while (queue.pop()) |entry| {
        const current = &seen.getPtr(entry.node).?.*.?;
        if (current.settled) continue;
        // Not used after the loop below, which may grow `seen`.
        current.settled = true;
        if (options.target == entry.node) break;
        const directions = [_]struct { enabled: bool, direction: Direction }{
            .{ .enabled = options.follow_out, .direction = .out },
            .{ .enabled = options.follow_in, .direction = .in },
        };
        for (directions) |step| {
            if (!step.enabled) continue;
            var edges = if (options.edge_type) |name| try executor.graph.edgesOfType(entry.node, step.direction, name) else try executor.graph.edgesOf(entry.node, step.direction);
            defer edges.deinit();
            while (try edges.next()) |edge| {
                const known = try seen.getOrPut(allocator, edge.neighbour);
                if (!known.found_existing) {
                    known.value_ptr.* = if (try takesPart(executor, edge.neighbour, options.label)) .{ .distance = std.math.inf(f64) } else null;
                }
                if (known.value_ptr.* == null) continue;
                const other = &known.value_ptr.*.?;
                // Before the settled check: a negative weight on a relationship
                // back to a settled node would otherwise go unnoticed.
                const cost = try relationshipCost(executor, allocator, edge.relationship, options.weight);
                if (other.settled) continue;
                const candidate = entry.distance + cost;
                if (candidate >= other.distance) continue;
                other.distance = candidate;
                if (options.target != null) {
                    const forward = step.direction == .out;
                    other.step = .{ .from = entry.node, .relationship = .{
                        .id = edge.relationship,
                        .src = if (forward) entry.node else edge.neighbour,
                        .dst = if (forward) edge.neighbour else entry.node,
                        .edge_type = try allocator.dupe(u8, edge.edge_type),
                    } };
                }
                try queue.push(allocator, .{ .distance = candidate, .node = edge.neighbour });
            }
        }
    }

    if (options.target) |target| {
        const reached = (seen.get(target) orelse return) orelse return;
        if (!reached.settled) return;
        const kept = executor.allocator;
        var path_nodes = std.ArrayList(u64).empty;
        var path_relationships = std.ArrayList(Relationship).empty;
        var at = target;
        try path_nodes.append(kept, at);
        while (seen.get(at).?.?.step) |step| {
            var relationship = step.relationship;
            relationship.edge_type = try kept.dupe(u8, relationship.edge_type);
            try path_relationships.append(kept, relationship);
            at = step.from;
            try path_nodes.append(kept, at);
        }
        std.mem.reverse(u64, path_nodes.items);
        std.mem.reverse(Relationship, path_relationships.items);
        try emit.row(emit.context, &.{
            .{ .node = target },
            distanceValue(reached.distance, options.weight),
            .{ .path = .{ .nodes = path_nodes.items, .relationships = path_relationships.items } },
        });
        return;
    }
    var settled = std.ArrayList(NodeId).empty;
    var entries = seen.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.*) |reached| {
            if (reached.settled) try settled.append(allocator, entry.key_ptr.*);
        }
    }
    std.mem.sort(NodeId, settled.items, {}, std.sort.asc(NodeId));
    for (settled.items) |id| {
        try emit.row(emit.context, &.{ .{ .node = id }, distanceValue(seen.get(id).?.?.distance, options.weight), .null });
    }
}

/// Whether `id` is a node the algorithm may use: it exists and, when a
/// label is given, has it.
fn takesPart(executor: *Executor, id: NodeId, label: ?[]const u8) ExecutionError!bool {
    if (label) |name| return executor.graph.hasLabel(id, name);
    return executor.graph.hasNode(id);
}

fn distanceValue(distance: f64, weight: ?[]const u8) Value {
    return if (weight == null) .{ .int = @intFromFloat(distance) } else .{ .float = distance };
}

fn relationshipCost(executor: *Executor, allocator: std.mem.Allocator, relationship: u64, weight: ?[]const u8) ExecutionError!f64 {
    const name = weight orelse return 1;
    const value = (try executor.graph.getEdgeProperty(relationship, name, allocator)) orelse {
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

fn participants(executor: *Executor, allocator: std.mem.Allocator, label: ?[]const u8) ExecutionError!Participants {
    var ids = std.ArrayList(NodeId).empty;
    var iterator = if (label) |name| try executor.graph.nodesWithLabel(name) else try executor.graph.allNodes();
    defer iterator.deinit();
    while (try iterator.next()) |id| try ids.append(allocator, id);
    var index = std.AutoHashMapUnmanaged(NodeId, u32).empty;
    try index.ensureTotalCapacity(allocator, @intCast(ids.items.len));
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

// ---------------------------------------------------------------------------
// Community detection: Louvain and Leiden.
//
// Unlike the algorithms above, these keep a weighted copy of the adjacency
// (one entry per relationship end, then one per pair of communities at each
// aggregation level), so their memory grows with the relationships. Nothing
// is random: nodes are visited in id order and ties go to the smaller
// community, so the same graph always gives the same answer.
// ---------------------------------------------------------------------------

/// How much a gain may differ and still count as equal, as a fraction of the
/// node's strength: gains are sums of weights, so an absolute tolerance would
/// make the result depend on the scale of the weights.
const gain_tolerance: f64 = 1e-12;

/// A weighted undirected graph in compressed form. `strength` of a node is
/// the sum of the weights of its relationship ends (a loop counts twice), so
/// the strengths add up to twice the total weight.
const Level = struct {
    count: usize,
    /// Weight of the relationship ends inside the node (loops, or what an aggregation folded in).
    inside: []f64,
    offsets: []u32,
    neighbour: []u32,
    weight: []f64,
    strength: []f64,
};

const WeightedEntry = struct { from: u32, to: u32, weight: f64 };

fn entryOrder(_: void, a: WeightedEntry, b: WeightedEntry) bool {
    if (a.from != b.from) return a.from < b.from;
    return a.to < b.to;
}

/// Builds a level from directed entries (both directions of each
/// relationship present) and the weight inside each node. Equal entries merge.
fn buildLevel(allocator: std.mem.Allocator, count: usize, inside: []f64, entries: []WeightedEntry) !Level {
    std.mem.sort(WeightedEntry, entries, {}, entryOrder);
    var offsets = try allocator.alloc(u32, count + 1);
    @memset(offsets, 0);
    var neighbour = try allocator.alloc(u32, entries.len);
    var weight = try allocator.alloc(f64, entries.len);
    var used: usize = 0;
    var previous: ?WeightedEntry = null;
    for (entries) |entry| {
        if (previous) |last| {
            if (last.from == entry.from and last.to == entry.to) {
                weight[used - 1] += entry.weight;
                continue;
            }
        }
        previous = entry;
        neighbour[used] = entry.to;
        weight[used] = entry.weight;
        offsets[entry.from + 1] += 1;
        used += 1;
    }
    for (0..count) |position| offsets[position + 1] += offsets[position];
    const strength = try allocator.alloc(f64, count);
    for (strength, 0..) |*slot, position| {
        var sum = inside[position];
        for (weight[offsets[position]..offsets[position + 1]]) |w| sum += w;
        slot.* = sum;
    }
    return .{ .count = count, .inside = inside, .offsets = offsets, .neighbour = neighbour[0..used], .weight = weight[0..used], .strength = strength };
}

/// The communities of `partition`, renumbered 0.. in order of first
/// appearance. Returns how many there are.
fn compact(allocator: std.mem.Allocator, partition: []const u32, count: usize) !struct { group: []u32, groups: usize } {
    const renumber = try allocator.alloc(u32, count);
    @memset(renumber, std.math.maxInt(u32));
    const group = try allocator.alloc(u32, partition.len);
    var groups: u32 = 0;
    for (partition, group) |community, *slot| {
        if (renumber[community] == std.math.maxInt(u32)) {
            renumber[community] = groups;
            groups += 1;
        }
        slot.* = renumber[community];
    }
    return .{ .group = group, .groups = groups };
}

/// Folds each group of nodes into one node.
fn aggregate(allocator: std.mem.Allocator, level: Level, group: []const u32, groups: usize) !Level {
    const inside = try allocator.alloc(f64, groups);
    @memset(inside, 0);
    var entries = std.ArrayList(WeightedEntry).empty;
    for (0..level.count) |node| {
        inside[group[node]] += level.inside[node];
        for (level.offsets[node]..level.offsets[node + 1]) |slot| {
            const from = group[node];
            const to = group[level.neighbour[slot]];
            if (from == to) {
                inside[from] += level.weight[slot];
            } else {
                try entries.append(allocator, .{ .from = from, .to = to, .weight = level.weight[slot] });
            }
        }
    }
    return buildLevel(allocator, groups, inside, entries.items);
}

/// Moves nodes, one at a time and in order, to the neighbouring community
/// that raises the modularity most, until no node moves. Returns whether any
/// node moved.
fn moveNodes(allocator: std.mem.Allocator, level: Level, partition: []u32, resolution: f64, two_m: f64) !bool {
    if (two_m <= 0) return false;
    const total = try allocator.alloc(f64, level.count);
    @memset(total, 0);
    for (partition, level.strength) |community, strength| total[community] += strength;
    const link = try allocator.alloc(f64, level.count);
    @memset(link, 0);
    const marked = try allocator.alloc(bool, level.count);
    @memset(marked, false);
    const touched = try allocator.alloc(u32, level.count);

    var moved_any = false;
    while (true) {
        var moved = false;
        for (0..level.count) |node| {
            const own = partition[node];
            const strength = level.strength[node];
            var touched_count: usize = 0;
            for (level.offsets[node]..level.offsets[node + 1]) |slot| {
                const community = partition[level.neighbour[slot]];
                if (!marked[community]) {
                    marked[community] = true;
                    touched[touched_count] = community;
                    touched_count += 1;
                }
                link[community] += level.weight[slot];
            }
            total[own] -= strength;
            const tolerance = gain_tolerance * strength;
            var best = own;
            var best_gain = link[own] - resolution * strength * total[own] / two_m;
            for (touched[0..touched_count]) |community| {
                if (community == own) continue;
                const gain = link[community] - resolution * strength * total[community] / two_m;
                if (gain > best_gain + tolerance) {
                    best = community;
                    best_gain = gain;
                } else if (best != own and @abs(gain - best_gain) <= tolerance and community < best) {
                    best = community;
                }
            }
            total[best] += strength;
            if (best != own) {
                partition[node] = best;
                moved = true;
            }
            for (touched[0..touched_count]) |community| {
                link[community] = 0;
                marked[community] = false;
            }
            link[own] = 0;
        }
        if (!moved) break;
        moved_any = true;
    }
    return moved_any;
}

/// Leiden's refinement: inside each community, nodes start alone and a node
/// that is well connected to its community may join a well connected
/// sub-community it touches, the one with the best gain. Every merge follows
/// a relationship, so each sub-community stays connected.
fn refine(allocator: std.mem.Allocator, level: Level, partition: []const u32, resolution: f64, two_m: f64) ![]u32 {
    const count = level.count;
    const refined = try allocator.alloc(u32, count);
    for (refined, 0..) |*slot, node| slot.* = @intCast(node);
    const community_strength = try allocator.alloc(f64, count);
    @memset(community_strength, 0);
    for (partition, level.strength) |community, strength| community_strength[community] += strength;

    // For each sub-community: its strength, its node count, and the weight of
    // the relationships that join it to the rest of its community.
    const sub_strength = try allocator.dupe(f64, level.strength);
    const sub_size = try allocator.alloc(u32, count);
    @memset(sub_size, 1);
    const outward = try allocator.alloc(f64, count);
    @memset(outward, 0);
    for (0..count) |node| {
        for (level.offsets[node]..level.offsets[node + 1]) |slot| {
            if (partition[level.neighbour[slot]] == partition[node]) outward[node] += level.weight[slot];
        }
    }
    const link = try allocator.alloc(f64, count);
    @memset(link, 0);
    const marked = try allocator.alloc(bool, count);
    @memset(marked, false);
    const touched = try allocator.alloc(u32, count);

    for (0..count) |node| {
        if (sub_size[refined[node]] != 1) continue;
        const community = partition[node];
        const strength = level.strength[node];
        const rest = community_strength[community] - strength;
        if (outward[node] < resolution * strength * rest / two_m) continue;

        var touched_count: usize = 0;
        for (level.offsets[node]..level.offsets[node + 1]) |slot| {
            const other = level.neighbour[slot];
            if (partition[other] != community) continue;
            const sub = refined[other];
            if (!marked[sub]) {
                marked[sub] = true;
                touched[touched_count] = sub;
                touched_count += 1;
            }
            link[sub] += level.weight[slot];
        }
        var best: ?u32 = null;
        var best_gain: f64 = 0;
        const tolerance = gain_tolerance * strength;
        for (touched[0..touched_count]) |sub| {
            if (sub == refined[node] or !(link[sub] > 0)) continue;
            const others = community_strength[community] - sub_strength[sub];
            if (outward[sub] < resolution * sub_strength[sub] * others / two_m) continue;
            const gain = link[sub] - resolution * strength * sub_strength[sub] / two_m;
            if (gain < -tolerance) continue;
            if (best == null or gain > best_gain + tolerance or (@abs(gain - best_gain) <= tolerance and sub < best.?)) {
                best = sub;
                best_gain = gain;
            }
        }
        if (best) |sub| {
            const old = refined[node];
            outward[sub] = outward[sub] + outward[old] - 2 * link[sub];
            sub_strength[sub] += strength;
            sub_size[sub] += 1;
            sub_size[old] = 0;
            refined[node] = sub;
        }
        for (touched[0..touched_count]) |sub| {
            link[sub] = 0;
            marked[sub] = false;
        }
    }
    return refined;
}

/// The modularity of a partition of `level`'s nodes, with the resolution
/// weighing the expected part.
fn modularity(allocator: std.mem.Allocator, level: Level, partition: []const u32, resolution: f64, two_m: f64) !f64 {
    if (two_m <= 0) return 0;
    const total = try allocator.alloc(f64, level.count);
    @memset(total, 0);
    var inside: f64 = 0;
    for (0..level.count) |node| {
        total[partition[node]] += level.strength[node];
        inside += level.inside[node];
        for (level.offsets[node]..level.offsets[node + 1]) |slot| {
            if (partition[level.neighbour[slot]] == partition[node]) inside += level.weight[slot];
        }
    }
    var expected: f64 = 0;
    for (total) |sum| expected += (sum / two_m) * (sum / two_m);
    return inside / two_m - resolution * expected;
}

const CommunityOptions = struct {
    label: ?[]const u8 = null,
    edge_type: ?[]const u8 = null,
    weight: ?[]const u8 = null,
    resolution: f64 = 1.0,
};

fn communityOptions(executor: *Executor, arguments: []const Value, name: []const u8) ExecutionError!CommunityOptions {
    var options = CommunityOptions{};
    if (arguments.len == 0) return options;
    if (arguments[0] != .map) {
        executor.fail(.type_mismatch, "{s}() takes its options as a map: {{label, type, weight, resolution}}", .{name});
        return error.TypeMismatch;
    }
    for (arguments[0].map) |option| {
        if (std.mem.eql(u8, option.key, "label")) {
            options.label = try stringOption(executor, option);
        } else if (std.mem.eql(u8, option.key, "type")) {
            options.edge_type = try stringOption(executor, option);
        } else if (std.mem.eql(u8, option.key, "weight")) {
            options.weight = try stringOption(executor, option);
        } else if (std.mem.eql(u8, option.key, "resolution")) {
            const resolution: f64 = switch (option.value) {
                .float => |x| x,
                .int => |n| @floatFromInt(n),
                else => -1,
            };
            if (!(resolution > 0) or std.math.isInf(resolution)) {
                executor.fail(.invalid_expression, "the option 'resolution' must be a number greater than 0", .{});
                return error.InvalidExpression;
            }
            options.resolution = resolution;
        } else {
            executor.fail(.invalid_expression, "unknown option '{s}' (expected label, type, weight, resolution)", .{option.key});
            return error.InvalidExpression;
        }
    }
    return options;
}

/// `algo.louvain({label, type, weight, resolution})`: the community of each
/// node that takes part, in node-id order.
pub fn louvain(executor: *Executor, arguments: []const Value, emit: Emit) ExecutionError!void {
    return communities(executor, arguments, emit, "algo.louvain", false);
}

/// `algo.leiden(...)`: like Louvain, with a refinement step that keeps every
/// community connected.
pub fn leiden(executor: *Executor, arguments: []const Value, emit: Emit) ExecutionError!void {
    return communities(executor, arguments, emit, "algo.leiden", true);
}

fn communities(executor: *Executor, arguments: []const Value, emit: Emit, name: []const u8, with_refinement: bool) ExecutionError!void {
    const options = try communityOptions(executor, arguments, name);
    // Working memory of this call only: a CALL run once per input row must
    // not pile up in the query's arena.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const allocator = scratch.allocator();
    const nodes = try participants(executor, allocator, options.label);
    if (nodes.ids.len == 0) return;
    const count = nodes.ids.len;

    // Level 0: relationships between the nodes that take part. A loop adds
    // two ends to its node; any other relationship adds one end to each side.
    const inside = try allocator.alloc(f64, count);
    @memset(inside, 0);
    var entries = std.ArrayList(WeightedEntry).empty;
    for (nodes.ids, 0..) |id, position| {
        var edges = try outgoing(executor, id, options.edge_type);
        defer edges.deinit();
        while (try edges.next()) |edge| {
            const other = nodes.index.get(edge.neighbour) orelse continue;
            const weight = try relationshipCost(executor, allocator, edge.relationship, options.weight);
            if (other == position) {
                inside[position] += 2 * weight;
            } else {
                try entries.append(allocator, .{ .from = @intCast(position), .to = other, .weight = weight });
                try entries.append(allocator, .{ .from = other, .to = @intCast(position), .weight = weight });
            }
        }
    }
    const base = try buildLevel(allocator, count, inside, entries.items);
    var two_m: f64 = 0;
    for (base.strength) |strength| two_m += strength;

    // `member[i]`: the node of the current level that original node i is in.
    const member = try allocator.alloc(u32, count);
    for (member, 0..) |*slot, position| slot.* = @intCast(position);
    var level = base;
    var partition = try allocator.alloc(u32, count);
    for (partition, 0..) |*slot, position| slot.* = @intCast(position);

    while (true) {
        _ = try moveNodes(allocator, level, partition, options.resolution, two_m);
        const communities_found = try compact(allocator, partition, level.count);
        if (communities_found.groups == level.count) break;
        if (!with_refinement) {
            for (member) |*slot| slot.* = communities_found.group[slot.*];
            level = try aggregate(allocator, level, communities_found.group, communities_found.groups);
            partition = try allocator.alloc(u32, level.count);
            for (partition, 0..) |*slot, position| slot.* = @intCast(position);
            continue;
        }
        const refined = try refine(allocator, level, partition, options.resolution, two_m);
        const parts = try compact(allocator, refined, level.count);
        if (parts.groups == level.count) break;
        const next_partition = try allocator.alloc(u32, parts.groups);
        for (0..level.count) |node| next_partition[parts.group[node]] = communities_found.group[node];
        for (member) |*slot| slot.* = parts.group[slot.*];
        level = try aggregate(allocator, level, parts.group, parts.groups);
        partition = next_partition;
    }

    // Name each community by the smallest node id in it.
    const key = try allocator.alloc(u32, count);
    const name_of = try allocator.alloc(u32, level.count);
    @memset(name_of, std.math.maxInt(u32));
    for (key, member, 0..) |*slot, at, position| {
        slot.* = partition[at];
        if (name_of[slot.*] == std.math.maxInt(u32)) name_of[slot.*] = @intCast(position);
    }
    const quality = try modularity(allocator, base, key, options.resolution, two_m);
    for (nodes.ids, key) |id, community| {
        try emit.row(emit.context, &.{ .{ .node = id }, .{ .int = try integerId(executor, nodes.ids[name_of[community]]) }, .{ .float = quality } });
    }
}

// ---------------------------------------------------------------------------
// Betweenness centrality (Brandes).
//
// Every source node runs a full shortest-path search, so each relationship is
// read once per source. Reading them from storage that often would dominate
// the cost, so this algorithm, like Louvain and Leiden, keeps a copy of the
// adjacency in memory (one entry per relationship end it may cross).
// ---------------------------------------------------------------------------

const BetweennessOptions = struct {
    label: ?[]const u8 = null,
    edge_type: ?[]const u8 = null,
    weight: ?[]const u8 = null,
    follow_out: bool = true,
    follow_in: bool = false,
    /// How many source nodes to search from; null: all of them (exact).
    samples: ?usize = null,
};

/// log(e^a + e^b) without leaving f64's range; -inf stands for a count of 0.
fn logarithmSum(a: f64, b: f64) f64 {
    const high = @max(a, b);
    if (high == -std.math.inf(f64)) return high;
    return high + std.math.log1p(@exp(@min(a, b) - high));
}

fn betweennessOptions(executor: *Executor, arguments: []const Value) ExecutionError!BetweennessOptions {
    var options = BetweennessOptions{};
    if (arguments.len == 0) return options;
    if (arguments[0] != .map) {
        executor.fail(.type_mismatch, "algo.betweenness() takes its options as a map: {{label, type, direction, weight, samples}}", .{});
        return error.TypeMismatch;
    }
    for (arguments[0].map) |option| {
        if (std.mem.eql(u8, option.key, "label")) {
            options.label = try stringOption(executor, option);
        } else if (std.mem.eql(u8, option.key, "type")) {
            options.edge_type = try stringOption(executor, option);
        } else if (std.mem.eql(u8, option.key, "weight")) {
            options.weight = try stringOption(executor, option);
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
        } else if (std.mem.eql(u8, option.key, "samples")) {
            if (option.value != .int or option.value.int < 1) {
                executor.fail(.invalid_expression, "the option 'samples' must be an integer of at least 1", .{});
                return error.InvalidExpression;
            }
            options.samples = std.math.cast(usize, option.value.int) orelse std.math.maxInt(usize);
        } else {
            executor.fail(.invalid_expression, "unknown option '{s}' (expected label, type, direction, weight, samples)", .{option.key});
            return error.InvalidExpression;
        }
    }
    return options;
}

/// The relationships a search may cross, by position of the node it stands
/// on: `neighbour[offsets[i]..offsets[i + 1]]` and their costs.
const Adjacency = struct {
    offsets: []u32,
    neighbour: []u32,
    cost: []f64,
};

fn betweennessAdjacency(executor: *Executor, allocator: std.mem.Allocator, nodes: Participants, options: BetweennessOptions) ExecutionError!Adjacency {
    const offsets = try allocator.alloc(u32, nodes.ids.len + 1);
    var neighbour = std.ArrayList(u32).empty;
    var cost = std.ArrayList(f64).empty;
    const directions = [_]struct { enabled: bool, direction: Direction }{
        .{ .enabled = options.follow_out, .direction = .out },
        .{ .enabled = options.follow_in, .direction = .in },
    };
    for (nodes.ids, 0..) |id, position| {
        offsets[position] = @intCast(neighbour.items.len);
        for (directions) |step| {
            if (!step.enabled) continue;
            var edges = if (options.edge_type) |name| try executor.graph.edgesOfType(id, step.direction, name) else try executor.graph.edgesOf(id, step.direction);
            defer edges.deinit();
            while (try edges.next()) |edge| {
                const other = nodes.index.get(edge.neighbour) orelse continue;
                const weight = try relationshipCost(executor, allocator, edge.relationship, options.weight);
                // Zero-cost cycles would give a node infinitely many shortest paths.
                if (weight == 0) {
                    executor.fail(.invalid_expression, "the weight '{s}' of relationship {d} must be greater than 0 for algo.betweenness()", .{ options.weight.?, edge.relationship });
                    return error.InvalidExpression;
                }
                // A loop is never part of a shortest path.
                if (other == position) continue;
                try neighbour.append(allocator, other);
                try cost.append(allocator, weight);
            }
        }
    }
    offsets[nodes.ids.len] = @intCast(neighbour.items.len);
    return .{ .offsets = offsets, .neighbour = neighbour.items, .cost = cost.items };
}

const PositionEntry = struct { distance: f64, position: u32 };

fn nearestPositionFirst(_: void, a: PositionEntry, b: PositionEntry) std.math.Order {
    const by_distance = std.math.order(a.distance, b.distance);
    return if (by_distance == .eq) std.math.order(a.position, b.position) else by_distance;
}

/// `algo.betweenness({label, type, direction, weight, samples})`: for each
/// node that takes part, in node-id order, how many shortest paths between
/// other nodes pass through it (each pair's share when it has several).
/// Parallel relationships are distinct paths. With `'both'` relationships
/// are undirected and each pair counts once. With `samples`, only that many
/// sources, spread evenly over the nodes in id order, are searched from and
/// the scores are scaled up by nodes / samples.
pub fn betweenness(executor: *Executor, arguments: []const Value, emit: Emit) ExecutionError!void {
    const options = try betweennessOptions(executor, arguments);
    // Working memory of this call only: a CALL run once per input row must
    // not pile up in the query's arena.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const allocator = scratch.allocator();
    const nodes = try participants(executor, allocator, options.label);
    const count = nodes.ids.len;
    if (count == 0) return;
    const adjacency = try betweennessAdjacency(executor, allocator, nodes, options);

    const score = try allocator.alloc(f64, count);
    @memset(score, 0);
    const distance = try allocator.alloc(f64, count);
    @memset(distance, std.math.inf(f64));
    const paths = try allocator.alloc(f64, count);
    @memset(paths, 0);
    const dependency = try allocator.alloc(f64, count);
    @memset(dependency, 0);
    // Nodes in the order the search settles them: non-decreasing distance.
    var order = try std.ArrayList(u32).initCapacity(allocator, count);
    var queue = std.PriorityQueue(PositionEntry, void, nearestPositionFirst).empty;

    const sources = @min(options.samples orelse count, count);
    for (0..sources) |sample| {
        // Evenly spread over the positions; every position when sources == count.
        const source: u32 = @intCast(sample * count / sources);
        order.clearRetainingCapacity();
        distance[source] = 0;
        if (options.weight == null) {
            order.appendAssumeCapacity(source);
            var head: usize = 0;
            while (head < order.items.len) : (head += 1) {
                const at = order.items[head];
                for (adjacency.neighbour[adjacency.offsets[at]..adjacency.offsets[at + 1]]) |next| {
                    if (distance[next] != std.math.inf(f64)) continue;
                    distance[next] = distance[at] + 1;
                    order.appendAssumeCapacity(next);
                }
            }
        } else {
            try queue.push(allocator, .{ .distance = 0, .position = source });
            while (queue.pop()) |entry| {
                if (entry.distance > distance[entry.position] or paths[entry.position] != 0) continue;
                // Marks the node settled; the real count is set below.
                paths[entry.position] = 1;
                order.appendAssumeCapacity(entry.position);
                const at = entry.position;
                for (adjacency.offsets[at]..adjacency.offsets[at + 1]) |slot| {
                    const next = adjacency.neighbour[slot];
                    const candidate = entry.distance + adjacency.cost[slot];
                    // A weight lost to rounding works as a zero cost, which
                    // could count paths around a cycle (see the zero check).
                    if (candidate == entry.distance) {
                        executor.fail(.invalid_expression, "a weight '{s}' is too small next to the path lengths for algo.betweenness() to tell the distances apart", .{options.weight.?});
                        return error.InvalidExpression;
                    }
                    if (candidate >= distance[next]) continue;
                    distance[next] = candidate;
                    try queue.push(allocator, .{ .distance = candidate, .position = next });
                }
            }
            for (order.items) |at| paths[at] = 0;
        }

        // Count shortest paths in settling order: every predecessor of a node
        // is settled before it, since costs are above 0.
        paths[source] = 1;
        for (order.items) |at| {
            for (adjacency.offsets[at]..adjacency.offsets[at + 1]) |slot| {
                const next = adjacency.neighbour[slot];
                if (distance[at] + adjacency.cost[slot] == distance[next]) paths[next] += paths[at];
            }
        }
        // Counts past f64's range (about 2^1024 paths) are counted again as
        // logarithms; only ratios of counts are used below.
        const logarithmic = for (order.items) |at| {
            if (std.math.isInf(paths[at])) break true;
        } else false;
        if (logarithmic) {
            for (order.items) |at| paths[at] = -std.math.inf(f64);
            paths[source] = 0;
            for (order.items) |at| {
                for (adjacency.offsets[at]..adjacency.offsets[at + 1]) |slot| {
                    const next = adjacency.neighbour[slot];
                    if (distance[at] + adjacency.cost[slot] == distance[next]) paths[next] = logarithmSum(paths[next], paths[at]);
                }
            }
        }
        // Accumulate dependencies in reverse order.
        var index = order.items.len;
        while (index > 0) {
            index -= 1;
            const at = order.items[index];
            var sum: f64 = 0;
            for (adjacency.offsets[at]..adjacency.offsets[at + 1]) |slot| {
                const next = adjacency.neighbour[slot];
                if (distance[at] + adjacency.cost[slot] == distance[next]) {
                    const share = if (logarithmic) @exp(paths[at] - paths[next]) else paths[at] / paths[next];
                    sum += share * (1 + dependency[next]);
                }
            }
            dependency[at] = sum;
            if (at != source) score[at] += sum;
        }
        for (order.items) |at| {
            distance[at] = std.math.inf(f64);
            paths[at] = 0;
            dependency[at] = 0;
        }
    }

    var scale: f64 = @as(f64, @floatFromInt(count)) / @as(f64, @floatFromInt(sources));
    // Undirected: every pair was searched from both ends.
    if (options.follow_out and options.follow_in) scale /= 2;
    for (nodes.ids, score) |id, value| {
        try emit.row(emit.context, &.{ .{ .node = id }, .{ .float = value * scale } });
    }
}

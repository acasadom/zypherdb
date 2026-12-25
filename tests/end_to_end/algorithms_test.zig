//! Graph algorithms called as procedures: `CALL algo.pageRank(...)`.

const std = @import("std");
const testing = std.testing;
const zypherdb = @import("zypherdb");

const Ast = zypherdb.Ast;
const Graph = zypherdb.Graph;
const Value = zypherdb.Value;

const support = @import("../support.zig");
const openStore = support.openStore;
const expectQuery = support.expectQuery;
const expectQueryError = support.expectQueryError;

fn int(n: i64) Value {
    return .{ .int = n };
}

fn boolean(b: bool) Value {
    return .{ .boolean = b };
}

fn string(s: []const u8) Value {
    return .{ .string = s };
}

test "pageRank gives every node of a ring the same score" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g, "CREATE (a:P)-[:R]->(b:P)-[:R]->(c:P)-[:R]->(a)", &.{});

    try expectQuery(&ast, &g,
        \\CALL algo.pageRank() YIELD node, score
        \\WHERE abs(score - 1.0 / 3.0) < 1e-9
        \\RETURN count(*)
    , &.{&.{int(3)}});
}

test "pageRank ranks the node everyone points at first, and the scores add up to 1" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g,
        \\CREATE (hub:P {name: 'hub'}), (a:P {name: 'a'}), (b:P {name: 'b'}), (c:P {name: 'c'}),
        \\       (a)-[:R]->(hub), (b)-[:R]->(hub), (c)-[:R]->(hub), (hub)-[:R]->(a)
    , &.{});

    try expectQuery(&ast, &g,
        \\CALL algo.pageRank() YIELD node, score
        \\RETURN node.name ORDER BY score DESC LIMIT 1
    , &.{&.{string("hub")}});
    try expectQuery(&ast, &g,
        \\CALL algo.pageRank({iterations: 50, damping: 0.9}) YIELD score
        \\RETURN abs(sum(score) - 1.0) < 1e-9
    , &.{&.{boolean(true)}});
}

test "pageRank shares the score of a node without relationships out, so the total stays 1" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g, "CREATE (:P {name: 'a'})-[:R]->(:P {name: 'b'})", &.{});

    try expectQuery(&ast, &g,
        \\CALL algo.pageRank() YIELD node, score
        \\RETURN node.name ORDER BY score DESC
    , &.{ &.{string("b")}, &.{string("a")} });
    try expectQuery(&ast, &g,
        \\CALL algo.pageRank() YIELD score
        \\RETURN abs(sum(score) - 1.0) < 1e-9
    , &.{&.{boolean(true)}});
}

test "pageRank looks only at the label and the relationship type it is given" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    // The KNOWS ring over People is symmetric; a Robot and a LIKES pile-up on 'x' must not count.
    try expectQuery(&ast, &g,
        \\CREATE (x:Person {name: 'x'}), (y:Person {name: 'y'}), (z:Person {name: 'z'}), (r:Robot),
        \\       (x)-[:KNOWS]->(y)-[:KNOWS]->(z)-[:KNOWS]->(x),
        \\       (y)-[:LIKES]->(x), (z)-[:LIKES]->(x), (r)-[:KNOWS]->(x)
    , &.{});

    try expectQuery(&ast, &g,
        \\CALL algo.pageRank({label: 'Person', type: 'KNOWS'}) YIELD node, score
        \\WHERE abs(score - 1.0 / 3.0) < 1e-9
        \\RETURN count(*)
    , &.{&.{int(3)}});
    try expectQuery(&ast, &g, "CALL algo.pageRank({label: 'Nobody'}) YIELD node RETURN count(*)", &.{&.{int(0)}});
}

test "pageRank on an empty graph gives no rows" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g, "CALL algo.pageRank() YIELD node RETURN count(*)", &.{&.{int(0)}});
}

test "pageRank refuses options it does not know or cannot use" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();

    try expectQueryError(&ast, &g, "CALL algo.pageRank({colour: 'red'}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.pageRank({damping: 1}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.pageRank({iterations: 0}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.pageRank({label: 3}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.pageRank(3) YIELD node RETURN node", error.TypeMismatch);
}

test "weaklyConnectedComponents names each component by its smallest node id" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    // Components: {a, b, c} (c points at b, so only a weak walk joins them), {d, e}, {f}.
    try expectQuery(&ast, &g,
        \\CREATE (a:P {n: 'a'}), (b:P {n: 'b'}), (c:P {n: 'c'}), (d:P {n: 'd'}), (e:P {n: 'e'}), (f:P {n: 'f'}),
        \\       (a)-[:R]->(b), (c)-[:R]->(b), (e)-[:R]->(d)
    , &.{});

    // A component is named by one of its own nodes: three nodes name themselves (a, d, f).
    try expectQuery(&ast, &g,
        \\CALL algo.weaklyConnectedComponents() YIELD node, component
        \\WHERE component = id(node)
        \\RETURN node.n ORDER BY node.n
    , &.{ &.{string("a")}, &.{string("d")}, &.{string("f")} });
    try expectQuery(&ast, &g,
        \\CALL algo.weaklyConnectedComponents() YIELD node, component
        \\WHERE node.n IN ['a', 'b', 'c']
        \\RETURN count(DISTINCT component)
    , &.{&.{int(1)}});

    try expectQuery(&ast, &g,
        \\CALL algo.weaklyConnectedComponents() YIELD node, component
        \\RETURN count(DISTINCT component)
    , &.{&.{int(3)}});
}

test "weaklyConnectedComponents honours label and type, and rejects bad options" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g,
        \\CREATE (a:P)-[:R]->(b:P)-[:S]->(c:P), (x:Q)-[:R]->(a)
    , &.{});

    try expectQuery(&ast, &g,
        \\CALL algo.weaklyConnectedComponents({type: 'R'}) YIELD component RETURN count(DISTINCT component)
    , &.{&.{int(2)}});
    try expectQuery(&ast, &g,
        \\CALL algo.weaklyConnectedComponents({label: 'P'}) YIELD component RETURN count(DISTINCT component)
    , &.{&.{int(1)}});
    try expectQuery(&ast, &g,
        \\CALL algo.weaklyConnectedComponents({label: 'Nope'}) YIELD component RETURN count(*)
    , &.{&.{int(0)}});
    try expectQueryError(&ast, &g, "CALL algo.weaklyConnectedComponents({damping: 0.5}) YIELD node RETURN node", error.InvalidExpression);
}

test "degree counts relationships by direction, label and type" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    // a -> b twice (parallel), b -> c (S), a -> a (loop), x:Q -> a; d is alone.
    try expectQuery(&ast, &g,
        \\CREATE (a:P {n: 'a'}), (b:P {n: 'b'}), (c:P {n: 'c'}), (d:P {n: 'd'}), (x:Q {n: 'x'}),
        \\       (a)-[:R]->(b), (a)-[:R]->(b), (b)-[:S]->(c), (a)-[:R]->(a), (x)-[:R]->(a)
    , &.{});

    try expectQuery(&ast, &g,
        \\CALL algo.degree() YIELD node, degree RETURN node.n, degree ORDER BY node.n
    , &.{ &.{ string("a"), int(3) }, &.{ string("b"), int(1) }, &.{ string("c"), int(0) }, &.{ string("d"), int(0) }, &.{ string("x"), int(1) } });
    try expectQuery(&ast, &g,
        \\CALL algo.degree({direction: 'in'}) YIELD node, degree RETURN node.n, degree ORDER BY node.n
    , &.{ &.{ string("a"), int(2) }, &.{ string("b"), int(2) }, &.{ string("c"), int(1) }, &.{ string("d"), int(0) }, &.{ string("x"), int(0) } });
    try expectQuery(&ast, &g,
        \\CALL algo.degree({direction: 'both'}) YIELD node, degree RETURN node.n, degree ORDER BY node.n
    , &.{ &.{ string("a"), int(5) }, &.{ string("b"), int(3) }, &.{ string("c"), int(1) }, &.{ string("d"), int(0) }, &.{ string("x"), int(1) } });
    try expectQuery(&ast, &g,
        \\CALL algo.degree({label: 'P', type: 'R', direction: 'in'}) YIELD node, degree RETURN node.n, degree ORDER BY node.n
    , &.{ &.{ string("a"), int(1) }, &.{ string("b"), int(2) }, &.{ string("c"), int(0) }, &.{ string("d"), int(0) } });
    try expectQueryError(&ast, &g, "CALL algo.degree({direction: 'up'}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.degree({damping: 0.5}) YIELD node RETURN node", error.InvalidExpression);
}

const two_triangles =
    \\CREATE (a:P {n: 'a'}), (b:P {n: 'b'}), (c:P {n: 'c'}), (d:P {n: 'd'}), (e:P {n: 'e'}), (f:P {n: 'f'}), (g:P {n: 'g'}),
    \\       (a)-[:R]->(b), (b)-[:R]->(c), (c)-[:R]->(a),
    \\       (d)-[:R]->(e), (e)-[:R]->(f), (f)-[:R]->(d), (c)-[:R]->(d)
;

test "louvain and leiden split two triangles joined by a bridge" {
    inline for (.{ "algo.louvain", "algo.leiden" }) |procedure| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buffer: [256]u8 = undefined;
        var store = try openStore(&tmp, &path_buffer);
        defer store.deinit();
        var g = Graph.init(&store, testing.allocator);
        var ast = Ast.init(testing.allocator);
        defer ast.deinit();
        try expectQuery(&ast, &g, two_triangles, &.{});

        // g is alone; the triangles are named by their smallest node id (0 and 3).
        try expectQuery(&ast, &g, "CALL " ++ procedure ++ "() YIELD node, community " ++
            \\RETURN node.n, community ORDER BY node.n
        , &.{
            &.{ string("a"), int(0) }, &.{ string("b"), int(0) }, &.{ string("c"), int(0) },
            &.{ string("d"), int(3) }, &.{ string("e"), int(3) }, &.{ string("f"), int(3) },
            &.{ string("g"), int(6) },
        });
        // 7 relationships: Q = 12/14 - (7/14)^2 - (7/14)^2 = 5/14.
        try expectQuery(&ast, &g, "CALL " ++ procedure ++ "() YIELD modularity " ++
            \\WITH DISTINCT modularity AS q RETURN abs(q - 5.0 / 14.0) < 1e-9
        , &.{&.{boolean(true)}});
    }
}

test "louvain and leiden use the weight, the label and the resolution" {
    inline for (.{ "algo.louvain", "algo.leiden" }) |procedure| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buffer: [256]u8 = undefined;
        var store = try openStore(&tmp, &path_buffer);
        defer store.deinit();
        var g = Graph.init(&store, testing.allocator);
        var ast = Ast.init(testing.allocator);
        defer ast.deinit();
        // a=b and c=d are strongly tied (10), b-c weakly (1); x:Q hangs off a.
        try expectQuery(&ast, &g,
            \\CREATE (a:P {n: 'a'}), (b:P {n: 'b'}), (c:P {n: 'c'}), (d:P {n: 'd'}), (x:Q {n: 'x'}),
            \\       (a)-[:R {w: 10}]->(b), (c)-[:R {w: 10}]->(d), (b)-[:R {w: 1}]->(c), (x)-[:R {w: 5}]->(a)
        , &.{});

        try expectQuery(&ast, &g, "CALL " ++ procedure ++ "({label: 'P', weight: 'w'}) YIELD node, community " ++
            \\RETURN node.n, community ORDER BY node.n
        , &.{ &.{ string("a"), int(0) }, &.{ string("b"), int(0) }, &.{ string("c"), int(2) }, &.{ string("d"), int(2) } });
        // A huge resolution makes every node its own community.
        try expectQuery(&ast, &g, "CALL " ++ procedure ++ "({weight: 'w', resolution: 1000}) YIELD community " ++
            \\RETURN count(DISTINCT community)
        , &.{&.{int(5)}});
        try expectQuery(&ast, &g, "CALL " ++ procedure ++ "({label: 'Nope'}) YIELD community RETURN count(*)", &.{&.{int(0)}});
        try expectQueryError(&ast, &g, "CALL " ++ procedure ++ "({resolution: 0}) YIELD node RETURN node", error.InvalidExpression);
        try expectQueryError(&ast, &g, "CALL " ++ procedure ++ "({damping: 0.5}) YIELD node RETURN node", error.InvalidExpression);
        try expectQueryError(&ast, &g, "CALL " ++ procedure ++ "({weight: 'missing'}) YIELD node RETURN node", error.InvalidExpression);
    }
}

fn float(x: f64) Value {
    return .{ .float = x };
}

test "dijkstra counts hops without a weight and respects direction" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    // a -> b -> c, a -> c is missing; d -> a; e is alone.
    try expectQuery(&ast, &g,
        \\CREATE (a:P {n: 'a'}), (b:P {n: 'b'}), (c:P {n: 'c'}), (d:P {n: 'd'}), (e:P {n: 'e'}),
        \\       (a)-[:R]->(b), (b)-[:R]->(c), (d)-[:R]->(a)
    , &.{});

    try expectQuery(&ast, &g,
        \\MATCH (s:P {n: 'a'}) CALL algo.dijkstra({source: s}) YIELD node, distance
        \\RETURN node.n, distance ORDER BY node.n
    , &.{ &.{ string("a"), int(0) }, &.{ string("b"), int(1) }, &.{ string("c"), int(2) } });
    try expectQuery(&ast, &g,
        \\MATCH (s:P {n: 'a'}) CALL algo.dijkstra({source: s, direction: 'in'}) YIELD node, distance
        \\RETURN node.n, distance ORDER BY node.n
    , &.{ &.{ string("a"), int(0) }, &.{ string("d"), int(1) } });
    try expectQuery(&ast, &g,
        \\MATCH (s:P {n: 'c'}) CALL algo.dijkstra({source: s, direction: 'both'}) YIELD node, distance
        \\RETURN node.n, distance ORDER BY node.n
    , &.{ &.{ string("a"), int(2) }, &.{ string("b"), int(1) }, &.{ string("c"), int(0) }, &.{ string("d"), int(3) } });
}

test "dijkstra uses the weight property and builds the path to a target" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    // The direct road a -> c costs 10; going through b costs 2 + 3.
    try expectQuery(&ast, &g,
        \\CREATE (a:P {n: 'a'}), (b:P {n: 'b'}), (c:P {n: 'c'}), (z:P {n: 'z'}),
        \\       (a)-[:ROAD {cost: 10}]->(c), (a)-[:ROAD {cost: 2}]->(b), (b)-[:ROAD {cost: 3.0}]->(c)
    , &.{});

    try expectQuery(&ast, &g,
        \\MATCH (s:P {n: 'a'}) CALL algo.dijkstra({source: s, weight: 'cost'}) YIELD node, distance
        \\RETURN node.n, distance ORDER BY node.n
    , &.{ &.{ string("a"), float(0) }, &.{ string("b"), float(2) }, &.{ string("c"), float(5) } });
    try expectQuery(&ast, &g,
        \\MATCH (s:P {n: 'a'}), (t:P {n: 'c'}) CALL algo.dijkstra({source: s, target: t, weight: 'cost'}) YIELD node, distance, path
        \\RETURN node.n, distance, length(path), [n IN nodes(path) | n.n]
    , &.{&.{ string("c"), float(5), int(2), .{ .list = &.{ string("a"), string("b"), string("c") } } }});
    // One search per row: each path outlives the search that found it.
    try expectQuery(&ast, &g,
        \\MATCH (s:P) WHERE s.n IN ['a', 'b'] MATCH (t:P {n: 'c'})
        \\CALL algo.dijkstra({source: s, target: t, weight: 'cost'}) YIELD path
        \\RETURN s.n, [r IN relationships(path) | type(r)] ORDER BY s.n
    , &.{
        &.{ string("a"), .{ .list = &.{ string("ROAD"), string("ROAD") } } },
        &.{ string("b"), .{ .list = &.{string("ROAD")} } },
    });
    // A target that cannot be reached gives no row.
    try expectQuery(&ast, &g,
        \\MATCH (s:P {n: 'a'}), (t:P {n: 'z'}) CALL algo.dijkstra({source: s, target: t}) YIELD node
        \\RETURN count(*)
    , &.{&.{int(0)}});
}

test "dijkstra refuses bad weights and bad options" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g, "CREATE (a:P {n: 'a'})-[:R {cost: -1}]->(b:P), (b)-[:R]->(c:P)", &.{});

    try expectQueryError(&ast, &g, "MATCH (s:P {n: 'a'}) CALL algo.dijkstra({source: s, weight: 'cost'}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "MATCH (s:P {n: 'a'}) CALL algo.dijkstra({source: s, weight: 'missing'}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.dijkstra({}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "MATCH (s:P) CALL algo.dijkstra({source: s, direction: 'up'}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "MATCH (s:P) CALL algo.dijkstra({source: 1}) YIELD node RETURN node", error.TypeMismatch);
}

test "a node id above 2^63 - 1 is refused at creation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);

    try g.addNode(std.math.maxInt(i64), "Edge");
    try testing.expectError(error.NodeIdTooLarge, g.addNode(@as(u64, std.math.maxInt(i64)) + 1, "Imported"));
    try testing.expectError(error.NodeIdTooLarge, g.addNode(std.math.maxInt(u64), ""));
    try testing.expect(!try g.hasNode(@as(u64, std.math.maxInt(i64)) + 1));
}

test "a caller-chosen top node id does not use up the ids below it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);

    try g.addNode(std.math.maxInt(i64), "Edge");
    const fresh = try g.allocateNodeId();
    try testing.expect(fresh < std.math.maxInt(i64));
    try g.addNode(fresh, "");

    // Just below the top: the counter reaches the top id, which is taken.
    try g.addNode(std.math.maxInt(i64) - 1, "");
    try testing.expectError(error.NodeIdsExhausted, g.allocateNodeId());
}

test "a database whose node id counter went past 2^63 - 1 still creates nodes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);

    // What 0.3.0 left after `add_node(2**63 + 5)`: the node, and the counter
    // just past it.
    const above: u64 = @as(u64, std.math.maxInt(i64)) + 5;
    try g.addNode(7, "");
    try store.putNode(above, "");
    var counter: [8]u8 = undefined;
    std.mem.writeInt(u64, &counter, above + 1, .big);
    try store.put("!", &counter);

    try testing.expectEqual(@as(u64, 8), try g.allocateNodeId());
    try testing.expectEqual(@as(u64, 9), try g.allocateNodeId());
}

test "id() and the algorithms refuse a stored id above 2^63 - 1 instead of crashing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g, "CREATE (a:P)-[:R]->(b:P)", &.{});
    // A database made before the limit existed: write the record the way
    // an older version did, around `addNode`.
    try store.putNode(@as(u64, std.math.maxInt(i64)) + 10, "");

    try expectQueryError(&ast, &g, "MATCH (n) RETURN id(n)", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.weaklyConnectedComponents() YIELD node, component RETURN node, component", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.louvain() YIELD node, community RETURN node, community", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.leiden() YIELD node, community RETURN node, community", error.InvalidExpression);
}

test "dijkstra refuses a negative weight on a relationship back to a settled node" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    // a -> b costs 1, a -> c costs 2, and c -> b costs -3: once b is settled
    // the search must still look at c -> b, not skip it. (With a target, a
    // relationship the search stops before reaching is not looked at.)
    try expectQuery(&ast, &g,
        \\CREATE (a:P {n: 'a'}), (b:P {n: 'b'}), (c:P {n: 'c'}),
        \\       (d:P {n: 'd'}), (a)-[:R {w: 1}]->(b), (a)-[:R {w: 2}]->(c), (c)-[:R {w: -3}]->(b), (b)-[:R {w: 5}]->(d)
    , &.{});

    try expectQueryError(&ast, &g, "MATCH (s:P {n: 'a'}) CALL algo.dijkstra({source: s, weight: 'w'}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g,
        \\MATCH (s:P {n: 'a'}), (t:P {n: 'd'}) CALL algo.dijkstra({source: s, target: t, weight: 'w'}) YIELD node RETURN node
    , error.InvalidExpression);
}

test "dijkstra finds the same paths however many nodes lie outside its reach" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g,
        \\CREATE (a:P {n: 'a'})-[:R]->(b:P {n: 'b'})-[:R]->(c:P {n: 'c'}), (a)-[:R]->(x:Q {n: 'x'})-[:R]->(c)
    , &.{});
    try expectQuery(&ast, &g, "UNWIND range(1, 500) AS i CREATE (:P {n: 'far'})", &.{});

    try expectQuery(&ast, &g,
        \\MATCH (s:P {n: 'a'}) CALL algo.dijkstra({source: s}) YIELD node, distance
        \\RETURN node.n, distance ORDER BY distance, node.n
    , &.{ &.{ string("a"), int(0) }, &.{ string("b"), int(1) }, &.{ string("x"), int(1) }, &.{ string("c"), int(2) } });
    // The label leaves x out, so c is reached only through b.
    try expectQuery(&ast, &g,
        \\MATCH (s:P {n: 'a'}), (t:P {n: 'c'}) CALL algo.dijkstra({source: s, target: t, label: 'P'}) YIELD distance, path
        \\RETURN distance, [n IN nodes(path) | n.n]
    , &.{&.{ int(2), .{ .list = &.{ string("a"), string("b"), string("c") } } }});
}

test "louvain and leiden give the same partition at any scale of the weights" {
    inline for (.{ "algo.louvain", "algo.leiden" }) |procedure| {
        inline for (.{ "1", "1e-13", "1e9" }) |scale| {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            var path_buffer: [256]u8 = undefined;
            var store = try openStore(&tmp, &path_buffer);
            defer store.deinit();
            var g = Graph.init(&store, testing.allocator);
            var ast = Ast.init(testing.allocator);
            defer ast.deinit();
            // Two triangles joined by a bridge, one tenth of the triangle weight.
            try expectQuery(&ast, &g, "CREATE (a:P {n: 'a'}), (b:P {n: 'b'}), (c:P {n: 'c'}), (d:P {n: 'd'}), (e:P {n: 'e'}), (f:P {n: 'f'}), " ++
                "(a)-[:R {w: " ++ scale ++ "}]->(b), (b)-[:R {w: " ++ scale ++ "}]->(c), (c)-[:R {w: " ++ scale ++ "}]->(a), " ++
                "(d)-[:R {w: " ++ scale ++ "}]->(e), (e)-[:R {w: " ++ scale ++ "}]->(f), (f)-[:R {w: " ++ scale ++ "}]->(d), " ++
                "(c)-[:R {w: " ++ scale ++ " * 0.1}]->(d)", &.{});
            try expectQuery(&ast, &g, "CALL " ++ procedure ++ "({weight: 'w'}) YIELD node, community " ++
                \\RETURN node.n, community ORDER BY node.n
            , &.{
                &.{ string("a"), int(0) }, &.{ string("b"), int(0) }, &.{ string("c"), int(0) },
                &.{ string("d"), int(3) }, &.{ string("e"), int(3) }, &.{ string("f"), int(3) },
            });
        }
    }
}

test "betweenness counts the shortest paths through each node, following direction" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g, "CREATE (:P {n: 'a'})-[:R]->(:P {n: 'b'})-[:R]->(:P {n: 'c'})-[:R]->(:P {n: 'd'})", &.{});

    const expected: []const []const Value = &.{
        &.{ string("a"), float(0) }, &.{ string("b"), float(2) },
        &.{ string("c"), float(2) }, &.{ string("d"), float(0) },
    };
    try expectQuery(&ast, &g, "CALL algo.betweenness() YIELD node, score RETURN node.n, score", expected);
    try expectQuery(&ast, &g, "CALL algo.betweenness({direction: 'in'}) YIELD node, score RETURN node.n, score", expected);
    // Undirected: each pair counts once, not once from each end.
    try expectQuery(&ast, &g, "CALL algo.betweenness({direction: 'both'}) YIELD node, score RETURN node.n, score", expected);
}

test "betweenness splits a pair between its shortest paths, and parallel relationships are distinct paths" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g,
        \\CREATE (a:P {n: 'a'}), (b:P {n: 'b'}), (c:P {n: 'c'}), (d:P {n: 'd'}),
        \\       (a)-[:R]->(b)-[:R]->(d), (a)-[:R]->(c)-[:R]->(d), (b)-[:R]->(b)
    , &.{});
    try expectQuery(&ast, &g, "CALL algo.betweenness() YIELD node, score RETURN node.n, score", &.{
        &.{ string("a"), float(0) },   &.{ string("b"), float(0.5) },
        &.{ string("c"), float(0.5) }, &.{ string("d"), float(0) },
    });

    try expectQuery(&ast, &g, "MATCH (a:P {n: 'a'}), (b:P {n: 'b'}) CREATE (a)-[:R]->(b)", &.{});
    try expectQuery(&ast, &g,
        \\CALL algo.betweenness() YIELD node, score
        \\RETURN node.n, abs(score - CASE node.n WHEN 'b' THEN 2.0 / 3.0 WHEN 'c' THEN 1.0 / 3.0 ELSE 0.0 END) < 1e-12
    , &.{
        &.{ string("a"), boolean(true) }, &.{ string("b"), boolean(true) },
        &.{ string("c"), boolean(true) }, &.{ string("d"), boolean(true) },
    });
}

test "betweenness stays finite and right when path counts pass f64's range" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    // A chain whose every link is doubled: 2^1099 shortest paths end to end.
    const count = 1100;
    for (1..count + 1) |id| try g.addNode(id, "C");
    for (1..count) |id| {
        _ = try g.addEdge(id, id + 1, "R");
        _ = try g.addEdge(id, id + 1, "R");
    }
    // Node k of the chain (from 0) lies on every path from the k before it to the rest.
    try expectQuery(&ast, &g, "CALL algo.betweenness() YIELD node, score WHERE id(node) = 551 RETURN abs(score / (550 * 549) - 1) < 1e-9", &.{&.{boolean(true)}});
    try expectQuery(&ast, &g, "CALL algo.betweenness() YIELD node, score WHERE score <> score RETURN count(*)", &.{&.{int(0)}});
    try expectQuery(&ast, &g, "CALL algo.betweenness({samples: 1}) YIELD node, score WHERE score <> score RETURN count(*)", &.{&.{int(0)}});
}

test "betweenness of a star's centre counts every pair of leaves" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g, "CREATE (c:P {n: 'centre'}) WITH c UNWIND range(1, 4) AS i CREATE (c)-[:R]->(:P {n: 'leaf'})", &.{});
    try expectQuery(&ast, &g, "CALL algo.betweenness({direction: 'both'}) YIELD node, score RETURN node.n, sum(score)", &.{
        &.{ string("centre"), float(6) }, &.{ string("leaf"), float(0) },
    });
    // Directed outwards, no leaf reaches another.
    try expectQuery(&ast, &g, "CALL algo.betweenness() YIELD node, score RETURN sum(score)", &.{&.{float(0)}});
}

test "betweenness with weights uses the cheapest paths and splits ties" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g,
        \\CREATE (a:P {n: 'a'}), (b:P {n: 'b'}), (c:P {n: 'c'}),
        \\       (a)-[:R {w: 1}]->(b)-[:R {w: 1.5}]->(c), (a)-[:S {w: 3}]->(c)
    , &.{});
    try expectQuery(&ast, &g, "CALL algo.betweenness({weight: 'w'}) YIELD node, score RETURN node.n, score", &.{
        &.{ string("a"), float(0) }, &.{ string("b"), float(1) }, &.{ string("c"), float(0) },
    });
    try expectQuery(&ast, &g, "MATCH ()-[r:S]->() SET r.w = 2.5", &.{});
    try expectQuery(&ast, &g, "CALL algo.betweenness({weight: 'w'}) YIELD node, score RETURN node.n, score", &.{
        &.{ string("a"), float(0) }, &.{ string("b"), float(0.5) }, &.{ string("c"), float(0) },
    });
    // Without weights the direct relationship is the only shortest path.
    try expectQuery(&ast, &g, "CALL algo.betweenness() YIELD node, score RETURN sum(score)", &.{&.{float(0)}});
    // Only R relationships: the one way from a to c goes through b.
    try expectQuery(&ast, &g, "CALL algo.betweenness({type: 'R'}) YIELD node, score RETURN node.n, score", &.{
        &.{ string("a"), float(0) }, &.{ string("b"), float(1) }, &.{ string("c"), float(0) },
    });
}

test "betweenness refuses a weight too small to change a distance" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    // 1.0 + 1e-17 == 1.0: b and c would sit at the same distance with a
    // shortest-path relationship each way between them.
    try expectQuery(&ast, &g,
        \\CREATE (a:P), (b:P), (c:P),
        \\       (a)-[:R {w: 1}]->(b)-[:R {w: 1e-17}]->(c)-[:R {w: 1e-17}]->(b)
    , &.{});
    try expectQueryError(&ast, &g, "CALL algo.betweenness({weight: 'w'}) YIELD node, score RETURN node, score", error.InvalidExpression);
}

test "betweenness leaves out nodes without the label, and the paths through them" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g, "CREATE (:P {n: 'a'})-[:R]->(:P {n: 'b'})-[:R]->(:Q {n: 'x'})-[:R]->(:P {n: 'c'})", &.{});
    try expectQuery(&ast, &g, "CALL algo.betweenness({label: 'P'}) YIELD node, score RETURN node.n, score", &.{
        &.{ string("a"), float(0) }, &.{ string("b"), float(0) }, &.{ string("c"), float(0) },
    });
}

test "betweenness with samples searches from evenly spread sources and scales the scores" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g, "CREATE (:P {n: 'a'})-[:R]->(:P {n: 'b'})-[:R]->(:P {n: 'c'})-[:R]->(:P {n: 'd'})", &.{});
    // As many samples as nodes, or more, is exact.
    try expectQuery(&ast, &g, "CALL algo.betweenness({samples: 10}) YIELD node, score RETURN node.n, score", &.{
        &.{ string("a"), float(0) }, &.{ string("b"), float(2) },
        &.{ string("c"), float(2) }, &.{ string("d"), float(0) },
    });
    // Sources a and c: from a, b lies on 2 paths and c on 1; from c, none. Scaled by 4 / 2.
    try expectQuery(&ast, &g, "CALL algo.betweenness({samples: 2}) YIELD node, score RETURN node.n, score", &.{
        &.{ string("a"), float(0) }, &.{ string("b"), float(4) },
        &.{ string("c"), float(2) }, &.{ string("d"), float(0) },
    });
}

test "betweenness rejects bad options and weights" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    var store = try openStore(&tmp, &path_buffer);
    defer store.deinit();
    var g = Graph.init(&store, testing.allocator);
    var ast = Ast.init(testing.allocator);
    defer ast.deinit();
    try expectQuery(&ast, &g, "CREATE (:P)-[:Z {w: 0}]->(:P)-[:N {w: -1}]->(:P)-[:T {w: 'x'}]->(:P)-[:S]->(:P)", &.{});
    // Directed path of 5 nodes: the middle three lie on 3, 4 and 3 paths.
    try expectQuery(&ast, &g, "CALL algo.betweenness() YIELD node, score RETURN sum(score)", &.{&.{float(10)}});
    try expectQueryError(&ast, &g, "CALL algo.betweenness(1) YIELD node RETURN node", error.TypeMismatch);
    try expectQueryError(&ast, &g, "CALL algo.betweenness({colour: 'red'}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.betweenness({direction: 'up'}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.betweenness({samples: 0}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.betweenness({samples: 1.5}) YIELD node RETURN node", error.InvalidExpression);
    // A weight of 0, negative, not a number, or missing.
    try expectQueryError(&ast, &g, "CALL algo.betweenness({weight: 'w', type: 'Z'}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.betweenness({weight: 'w', type: 'N'}) YIELD node RETURN node", error.InvalidExpression);
    try expectQueryError(&ast, &g, "CALL algo.betweenness({weight: 'w', type: 'T'}) YIELD node RETURN node", error.TypeMismatch);
    try expectQueryError(&ast, &g, "CALL algo.betweenness({weight: 'w', type: 'S'}) YIELD node RETURN node", error.InvalidExpression);
}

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

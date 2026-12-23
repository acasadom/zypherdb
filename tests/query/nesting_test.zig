//! Deeply nested statements are an error, not a stack overflow: the parser
//! stops past `max_depth` levels of recursion and rejects a syntax tree
//! deeper than that, and what it accepts runs on a small thread stack.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const zypherdb = @import("zypherdb");

const c_api = zypherdb.c_api;
const ErrorCode = zypherdb.diagnostics.ErrorCode;
const testPath = @import("../support.zig").testPath;

/// A way of nesting a statement `levels` deep, and the most levels the
/// parser accepts for it: 256 less the levels the statement around it takes,
/// divided by the levels one step takes (two for `CALL { }`, the call and
/// its query, and for `FOREACH`).
const Kind = struct {
    name: []const u8,
    deepest: usize,
    write: *const fn (writer: *std.Io.Writer, levels: usize) std.Io.Writer.Error!void,
};

const kinds = [_]Kind{
    .{ .name = "parentheses", .deepest = 254, .write = writeParentheses },
    .{ .name = "lists", .deepest = 251, .write = writeLists },
    .{ .name = "NOT", .deepest = 251, .write = writeNots },
    .{ .name = "negation", .deepest = 250, .write = writeNegations },
    .{ .name = "OR chain", .deepest = 252, .write = writeOrChain },
    .{ .name = "+ chain", .deepest = 252, .write = writePlusChain },
    .{ .name = "CALL subqueries", .deepest = 125, .write = writeCallSubqueries },
    .{ .name = "FOREACH", .deepest = 126, .write = writeForeaches },
};

fn writeParentheses(writer: *std.Io.Writer, levels: usize) std.Io.Writer.Error!void {
    try writer.writeAll("RETURN ");
    try writer.splatByteAll('(', levels);
    try writer.writeAll("1");
    try writer.splatByteAll(')', levels);
}

fn writeLists(writer: *std.Io.Writer, levels: usize) std.Io.Writer.Error!void {
    try writer.writeAll("RETURN ");
    try writer.splatByteAll('[', levels);
    try writer.writeAll("1");
    try writer.splatByteAll(']', levels);
}

fn writeNots(writer: *std.Io.Writer, levels: usize) std.Io.Writer.Error!void {
    try writer.writeAll("RETURN ");
    for (0..levels) |_| try writer.writeAll("NOT ");
    try writer.writeAll("true");
}

fn writeNegations(writer: *std.Io.Writer, levels: usize) std.Io.Writer.Error!void {
    try writer.writeAll("RETURN ");
    for (0..levels) |_| try writer.writeAll("- ");
    try writer.writeAll("toInteger('1')");
}

fn writeOrChain(writer: *std.Io.Writer, terms: usize) std.Io.Writer.Error!void {
    try writer.writeAll("RETURN false");
    for (1..terms) |_| try writer.writeAll(" OR false");
}

fn writePlusChain(writer: *std.Io.Writer, terms: usize) std.Io.Writer.Error!void {
    try writer.writeAll("RETURN 1");
    for (1..terms) |_| try writer.writeAll(" + 1");
}

fn writeCallSubqueries(writer: *std.Io.Writer, levels: usize) std.Io.Writer.Error!void {
    for (0..levels) |_| try writer.writeAll("CALL { ");
    try writer.writeAll("RETURN 1 AS x");
    for (0..levels) |_| try writer.writeAll(" } RETURN x");
}

fn writeForeaches(writer: *std.Io.Writer, levels: usize) std.Io.Writer.Error!void {
    for (0..levels) |level| try writer.print("FOREACH (x{d} IN [1] | ", .{level});
    try writer.writeAll("CREATE ()");
    try writer.splatByteAll(')', levels);
}

const Outcome = union(enum) { ok, failed: struct { code: ErrorCode, message: []const u8 } };

/// Runs `kind` nested `levels` deep. A failure's message lives in `buffer`.
fn run(context: *c_api.Context, kind: Kind, levels: usize, buffer: []u8) !Outcome {
    var query: std.Io.Writer.Allocating = .init(testing.allocator);
    defer query.deinit();
    try kind.write(&query.writer, levels);
    const text = query.written();
    if (c_api.zypherdb_query(context, text.ptr, text.len)) |result| {
        c_api.zypherdb_result_free(result);
        return .ok;
    }
    var len: usize = 0;
    const message = c_api.zypherdb_last_error(context, &len)[0..len];
    const copied = buffer[0..@min(len, buffer.len)];
    @memcpy(copied, message[0..copied.len]);
    return .{ .failed = .{ .code = @fromBackingInt(@intCast(c_api.zypherdb_error_code(context))), .message = copied } };
}

fn openTemporary(tmp: *std.testing.TmpDir, path_buffer: []u8) *c_api.Context {
    const path = testPath(tmp, path_buffer[0..256]);
    return c_api.zypherdb_open(path.ptr, path.len).?;
}

test "the deepest accepted nesting of each kind runs, one level more is a parse error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const context = openTemporary(&tmp, &path_buffer);
    defer c_api.zypherdb_close(context);

    var buffer: [256]u8 = undefined;
    for (kinds) |kind| {
        errdefer std.debug.print("kind: {s}\n", .{kind.name});
        try testing.expectEqual(Outcome.ok, try run(context, kind, kind.deepest, &buffer));
        const outcome = try run(context, kind, kind.deepest + 1, &buffer);
        try testing.expect(outcome == .failed);
        try testing.expectEqual(ErrorCode.parse, outcome.failed.code);
        try testing.expectEqualStrings("the statement is nested too deeply (more than 256 levels)", outcome.failed.message);
    }
}

test "nesting far past the limit is an error, not a crash" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const context = openTemporary(&tmp, &path_buffer);
    defer c_api.zypherdb_close(context);

    var buffer: [256]u8 = undefined;
    for (kinds) |kind| {
        errdefer std.debug.print("kind: {s}\n", .{kind.name});
        const outcome = try run(context, kind, 20_000, &buffer);
        try testing.expect(outcome == .failed);
        try testing.expectEqual(ErrorCode.parse, outcome.failed.code);
    }
}

/// The deepest accepted statements, run on a thread whose stack is 1 MiB
/// (the default on Windows) in release builds; Debug frames are several
/// times larger.
fn runDeepestOnThread(context: *c_api.Context, failures: *usize) void {
    var buffer: [256]u8 = undefined;
    for (kinds) |kind| {
        const outcome = run(context, kind, kind.deepest, &buffer) catch {
            failures.* += 1;
            continue;
        };
        if (outcome != .ok) failures.* += 1;
    }
}

test "the deepest accepted nesting runs on a 1 MiB thread stack" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const context = openTemporary(&tmp, &path_buffer);
    defer c_api.zypherdb_close(context);

    const stack_size: usize = if (builtin.mode == .debug) 8 << 20 else 1 << 20;
    var failures: usize = 0;
    const thread = try std.Thread.spawn(.{ .stack_size = stack_size }, runDeepestOnThread, .{ context, &failures });
    thread.join();
    try testing.expectEqual(0, failures);
}

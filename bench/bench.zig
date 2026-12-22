const std = @import("std");
const builtin = @import("builtin");
const Kivi = @import("kivi").Kivi;

const path = "bench.db";
const counts = [_]usize{ 1_000, 10_000, 100_000, 1_000_000 };
const sizes = [_]struct { key: usize, val: usize }{
    .{ .key = 10, .val = 100 },
    .{ .key = 100, .val = 1000 },
    .{ .key = 1000, .val = 10000 },
};

const Result = struct { n: usize, key: usize, val: usize, put: u64, get: u64, del: u64 };

pub fn main(init: std.process.Init) !void {
    var results: [counts.len * sizes.len]Result = undefined;
    var len: usize = 0;

    for (counts) |n| {
        for (sizes) |s| {
            if (n == 1_000_000 and s.val == 10000) continue;
            std.debug.print("running n={d} key={d} val={d}...\n", .{ n, s.key, s.val });
            results[len] = try run(init.gpa, init.io, n, s.key, s.val);
            len += 1;
        }
    }

    std.debug.print("\noptimize: {t}, values in ns/op\n", .{builtin.optimize});
    std.debug.print("| {s:>8} | {s:>5} | {s:>6} | {s:>8} | {s:>8} | {s:>8} |\n", .{ "n", "key", "value", "put", "get", "del" });
    std.debug.print("|---------:|------:|-------:|---------:|---------:|---------:|\n", .{});
    for (results[0..len]) |r| {
        std.debug.print("| {d:>8} | {d:>5} | {d:>6} | {d:>8} | {d:>8} | {d:>8} |\n", .{ r.n, r.key, r.val, r.put, r.get, r.del });
    }
}

fn run(gpa: std.mem.Allocator, io: std.Io, n: usize, key_len: usize, val_len: usize) !Result {
    // everything below is prepared before any timing starts
    const keys = try gpa.alloc(u8, n * key_len);
    defer gpa.free(keys);
    for (0..n) |i| fillKey(keys[i * key_len ..][0..key_len], i);

    const value = try gpa.alloc(u8, val_len);
    defer gpa.free(value);
    @memset(value, 'v');

    // get and del visit the keys in random order
    const order = try gpa.alloc(usize, n);
    defer gpa.free(order);
    for (order, 0..) |*o, i| o.* = i;
    var prng = std.Random.DefaultPrng.init(42);
    prng.random().shuffle(usize, order);

    const dir = std.Io.Dir.cwd();
    dir.deleteFile(io, path) catch |err| if (err != error.FileNotFound) return err;
    var db = try Kivi.open(gpa, io, dir, path);
    defer {
        db.close();
        dir.deleteFile(io, path) catch {};
    }

    var start = now(io);
    for (0..n) |i| try db.put(keys[i * key_len ..][0..key_len], value);
    const put = perOp(io, start, n);

    start = now(io);
    for (order) |i| {
        const got = (try db.get(gpa, keys[i * key_len ..][0..key_len])) orelse return error.Missing;
        gpa.free(got);
    }
    const get = perOp(io, start, n);

    start = now(io);
    for (order) |i| {
        if (!try db.del(keys[i * key_len ..][0..key_len])) return error.Missing;
    }
    const del = perOp(io, start, n);

    return .{ .n = n, .key = key_len, .val = val_len, .put = put, .get = get, .del = del };
}

/// unique key: 'k' padding followed by the index as decimal digits
fn fillKey(key: []u8, index: usize) void {
    @memset(key, 'k');
    var rest = index;
    var pos = key.len;
    while (true) {
        pos -= 1;
        key[pos] = '0' + @as(u8, @intCast(rest % 10));
        rest /= 10;
        if (rest == 0) break;
    }
}

fn now(io: std.Io) std.Io.Timestamp {
    return std.Io.Clock.awake.now(io);
}

fn perOp(io: std.Io, start: std.Io.Timestamp, n: usize) u64 {
    const ns: u64 = @intCast(start.untilNow(io, .awake).toNanoseconds());
    return ns / n;
}

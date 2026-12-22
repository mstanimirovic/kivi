const std = @import("std");
const Kivi = @import("kivi").Kivi;

const n = 100000;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const dir = std.Io.Dir.cwd();

    dir.deleteFile(io, "bench.db") catch |err| if (err != error.FileNotFound) return err;
    var db = try Kivi.open(gpa, io, dir, "bench.db");
    defer db.close();

    const value: [100]u8 = @splat('x');
    var key_buf: [32]u8 = undefined;

    var start = std.Io.Clock.awake.now(io);
    for (0..n) |i| {
        const key = try std.mem.print(&key_buf, "key:{d}", .{i});
        try db.put(key, &value);
    }
    report("put", start.untilNow(io, .awake).toNanoseconds());

    start = std.Io.Clock.awake.now(io);
    for (0..n) |i| {
        const key = try std.mem.print(&key_buf, "key:{d}", .{i});
        const got = (try db.get(gpa, key)) orelse return error.Missing;
        gpa.free(got);
    }
    report("get", start.untilNow(io, .awake).toNanoseconds());
}

fn report(name: []const u8, ns: i96) void {
    std.debug.print("{s}: {d} ns/op\n", .{ name, @divTrunc(ns, n) });
}

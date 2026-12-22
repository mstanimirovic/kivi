const std = @import("std");
const Kivi = @import("kivi").Kivi;

const gpa = std.heap.c_allocator;

const Handle = struct { threaded: std.Io.Threaded, db: Kivi };

const Status = enum(c_int) {
    ok = 0,
    not_found = 1,
    invalid = -1,
    corrupted = -2,
    too_large = -3,
    no_memory = -4,
    io = -5,
};

fn status(err: anyerror) Status {
    return switch (err) {
        error.Invalid => .invalid,
        error.Corrupted => .corrupted,
        error.TooLarge => .too_large,
        error.OutOfMemory => .no_memory,
        else => .io,
    };
}

fn openHandle(path: []const u8) !*Handle {
    const h = try gpa.create(Handle); // na heapu, da adresa ostane stabilna
    errdefer gpa.destroy(h);
    h.threaded = .init(gpa, .{});
    errdefer h.threaded.deinit();
    h.db = try Kivi.open(gpa, h.threaded.io(), std.Io.Dir.cwd(), path);
    return h;
}

export fn kivi_open(path: [*:0]const u8, out: *?*Handle) Status {
    out.* = openHandle(std.mem.span(path)) catch |err| return status(err);
    return .ok;
}

export fn kivi_close(h: *Handle) void {
    h.db.close();
    h.threaded.deinit();
    gpa.destroy(h);
}

export fn kivi_put(h: *Handle, key: [*]const u8, key_len: usize, val: [*]const u8, val_len: usize) Status {
    h.db.put(key[0..key_len], val[0..val_len]) catch |err| return status(err);
    return .ok;
}

export fn kivi_get(h: *Handle, key: [*]const u8, key_len: usize, out: *?[*]u8, out_len: *usize) Status {
    out.* = null;
    out_len.* = 0;
    const found = h.db.get(gpa, key[0..key_len]) catch |err| return status(err);
    const value = found orelse return .not_found;
    out.* = value.ptr;
    out_len.* = value.len;
    return .ok;
}

export fn kivi_del(h: *Handle, key: [*]const u8, key_len: usize) Status {
    const removed = h.db.del(key[0..key_len]) catch |err| return status(err);
    return if (removed) .ok else .not_found;
}

export fn kivi_free(ptr: ?[*]u8, len: usize) void {
    if (ptr) |p| gpa.free(p[0..len]);
}

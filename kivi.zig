const std = @import("std");

const Entry = struct { val_offset: u64, val_len: u32 };

// this goes at the beginning of the file
const magic = "KIVI";

/// crc 32, key_len 32, val_len 32
const header_len = 12;
const tombstone = std.math.maxInt(u32);

const max_key_size = 65535;
const max_value_size = 1024 * 1024;

const KiviError = error{ Invalid, Corrupted, TooLarge };

const Kivi = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    keydir: std.StringHashMapUnmanaged(Entry) = .empty,
    end: u64 = 0,

    pub fn open(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) !Kivi {
        const file = try dir.createFile(io, path, .{ .read = true, .truncate = false });
        var db: Kivi = .{ .gpa = gpa, .io = io, .file = file };
        errdefer db.close();
        try db.checkMagic();
        try db.load();
        return db;
    }

    pub fn close(self: *Kivi) void {
        var it = self.keydir.keyIterator();
        while (it.next()) |key| {
            self.gpa.free(key.*);
        }
        self.keydir.deinit(self.gpa);
        self.file.close(self.io);
    }

    fn load(self: *Kivi) !void {
        const len = try self.file.length(self.io);
        var pos: u64 = magic.len;
        while (len - pos >= header_len) {
            var h: [header_len]u8 = undefined;
            if (try self.file.readPositionalAll(self.io, &h, pos) != header_len) {
                break;
            }

            const crc = std.mem.readInt(u32, h[0..4], .little);
            const klen = std.mem.readInt(u32, h[4..8], .little);
            const vlen = std.mem.readInt(u32, h[8..12], .little);

            const size: u32 = if (vlen == tombstone) 0 else vlen;
            const body_len = @as(u64, klen) + size;
            if (body_len > len - pos - header_len) break;

            const body = try self.gpa.alloc(u8, @intCast(body_len));
            defer self.gpa.free(body);

            if (try self.file.readPositionalAll(self.io, body, pos + header_len) != body.len) break;

            var hasher = std.hash.Crc32.init();
            hasher.update(h[4..]);
            hasher.update(body);
            if (hasher.final() != crc) {
                if (pos + header_len + body_len == len) break; // bad tail
                return error.Corrupted; // data continues after
            }

            const key = body[0..klen];
            if (vlen == tombstone) {
                if (self.keydir.fetchRemove(key)) |old| self.gpa.free(old.key);
            } else {
                try self.setEntry(key, .{
                    .val_offset = pos + header_len + klen,
                    .val_len = vlen,
                });
            }
            pos += header_len + body_len;
        }

        if (pos < len) try self.file.setLength(self.io, pos);
        self.end = pos;
    }

    fn checkMagic(self: *Kivi) !void {
        if (try self.file.length(self.io) == 0) {
            try self.file.writePositionalAll(self.io, magic, 0);
        } else {
            var h: [4]u8 = undefined;
            if (try self.file.readPositionalAll(self.io, &h, 0) != 4) return KiviError.Invalid;
            if (!std.mem.eql(u8, &h, magic)) return KiviError.Invalid;
        }
    }

    fn setEntry(self: *Kivi, key: []const u8, entry: Entry) !void {
        if (self.keydir.getPtr(key)) |existing| {
            existing.* = entry;
            return;
        }
        const owned = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(owned);
        try self.keydir.put(self.gpa, owned, entry);
    }

    pub fn put(self: *Kivi, key: []const u8, value: []const u8) !void {
        if (key.len > max_key_size or value.len > max_value_size) return KiviError.TooLarge;
        var h: [header_len]u8 = undefined;

        std.mem.writeInt(u32, h[4..8], @intCast(key.len), .little);
        std.mem.writeInt(u32, h[8..12], @intCast(value.len), .little);

        var hasher = std.hash.Crc32.init();
        hasher.update(h[4..12]);
        hasher.update(key);
        hasher.update(value);
        std.mem.writeInt(u32, h[0..4], hasher.final(), .little);

        // if any write fails, then revert file to old state
        errdefer self.file.setLength(self.io, self.end) catch {};
        try self.file.writePositionalAll(self.io, &h, self.end);
        try self.file.writePositionalAll(self.io, key, self.end + header_len);
        try self.file.writePositionalAll(self.io, value, self.end + header_len + key.len);
        try self.file.sync(self.io);

        try self.setEntry(key, .{
            .val_offset = self.end + header_len + key.len,
            .val_len = @intCast(value.len),
        });

        self.end += header_len + key.len + value.len;
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var db = Kivi.open(gpa, io, std.Io.Dir.cwd(), "data.db") catch |err| {
        switch (err) {
            error.Invalid => std.log.err("data.db is not a KIVI db", .{}),
            error.Corrupted => std.log.err("data.db is corrupted", .{}),
            else => std.log.err("cannot open a db: {t}", .{err}),
        }
        return err;
    };
    defer db.close();

    try db.put("pero", "micic");
}

test "opening an empty db" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var db = try Kivi.open(std.testing.allocator, std.testing.io, tmp.dir, "data.db");
    defer db.close();
    try std.testing.expectEqual(4, db.end);
}

const t = std.testing;

fn openTmp(dir: std.Io.Dir) !Kivi {
    return Kivi.open(t.allocator, t.io, dir, "data.db");
}

fn expectValue(db: *Kivi, key: []const u8, expected: []const u8) !void {
    const e = db.keydir.get(key) orelse return error.KeyMissing;
    const buf = try t.allocator.alloc(u8, e.val_len);
    defer t.allocator.free(buf);
    const n = try db.file.readPositionalAll(t.io, buf, e.val_offset);
    try t.expectEqualStrings(expected, buf[0..n]);
}

test "put writes the value and sets end" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openTmp(tmp.dir);
    defer db.close();

    try db.put("a", "1");

    try expectValue(&db, "a", "1");
    try t.expectEqual(18, db.end); // 4 + 12 + 1 + 1
    try t.expectEqual(18, try db.file.length(t.io));
}

test "write over, empty value and opening two times" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var db = try openTmp(tmp.dir);
        defer db.close();
        try db.put("a", "1");
        try db.put("b", "");
        try db.put("a", "novo");
    }
    var db = try openTmp(tmp.dir);
    defer db.close();

    try t.expectEqual(2, db.keydir.count());
    try expectValue(&db, "a", "novo");
    try expectValue(&db, "b", "");
}

test "unfinished tail is thrown away" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var db = try openTmp(tmp.dir);
        defer db.close();
        try db.put("a", "1");
        try db.put("b", "2");
        try db.file.setLength(t.io, db.end - 1);
    }
    var db = try openTmp(tmp.dir);
    defer db.close();

    try expectValue(&db, "a", "1");
    try t.expect(db.keydir.get("b") == null);
    try t.expectEqual(18, db.end);
}

test "error in the middle throws Corrupted" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var db = try openTmp(tmp.dir);
        defer db.close();
        try db.put("a", "1");
        try db.put("b", "2");
        try db.file.writePositionalAll(t.io, "X", 17);
    }
    try t.expectError(error.Corrupted, openTmp(tmp.dir));
}

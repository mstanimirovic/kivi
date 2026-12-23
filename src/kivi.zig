const std = @import("std");

const Entry = struct { val_offset: u64, val_len: u32 };

// this goes at the beginning of the file
pub const magic = "KIVI";

/// crc 32, key_len 32, val_len 32
const header_len = 12;
const tombstone = std.math.maxInt(u32);

pub const max_key_size = 65535;
pub const max_value_size = 1024 * 1024;

pub const KiviError = error{ Invalid, Corrupted, TooLarge };

pub const Kivi = struct {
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

        const rec_len = header_len + key.len + value.len;
        const record = try self.gpa.alloc(u8, rec_len);
        defer self.gpa.free(record);

        const h = record[0..header_len];

        std.mem.writeInt(u32, h[4..8], @intCast(key.len), .little);
        std.mem.writeInt(u32, h[8..12], @intCast(value.len), .little);

        @memcpy(record[header_len..][0..key.len], key);
        @memcpy(record[header_len + key.len ..], value);

        var hasher = std.hash.Crc32.init();
        hasher.update(record[4..]);
        std.mem.writeInt(u32, h[0..4], hasher.final(), .little);

        // if any write fails, then revert file to old state
        errdefer self.file.setLength(self.io, self.end) catch {};
        try self.file.writePositionalAll(self.io, record, self.end);

        try self.setEntry(key, .{
            .val_offset = self.end + header_len + key.len,
            .val_len = @intCast(value.len),
        });

        self.end += header_len + key.len + value.len;
    }

    /// returns heap allocated memory.
    /// must be freed by the user.
    pub fn get(self: *Kivi, a: std.mem.Allocator, key: []const u8) !?[]u8 {
        const entry = self.keydir.get(key) orelse return null;

        const value = try a.alloc(u8, entry.val_len);
        errdefer a.free(value);

        const bytes_read = try self.file.readPositionalAll(self.io, value, entry.val_offset);

        if (bytes_read != entry.val_len) {
            return KiviError.Corrupted;
        }

        return value;
    }

    pub fn del(self: *Kivi, key: []const u8) !bool {
        if (!self.keydir.contains(key)) return false;

        const record_len = header_len + key.len;
        const record = try self.gpa.alloc(u8, record_len);
        defer self.gpa.free(record);

        const h = record[0..header_len];
        std.mem.writeInt(u32, h[4..8], @intCast(key.len), .little);
        std.mem.writeInt(u32, h[8..12], tombstone, .little);

        @memcpy(record[header_len..], key);

        var hasher = std.hash.Crc32.init();
        hasher.update(record[4..]);
        std.mem.writeInt(u32, h[0..4], hasher.final(), .little);

        // in case any writes to the file fails
        errdefer self.file.setLength(self.io, self.end) catch {};
        try self.file.writePositionalAll(self.io, record, self.end);

        self.end += header_len + key.len;
        if (self.keydir.fetchRemove(key)) |old| {
            self.gpa.free(old.key);
        }
        return true;
    }

    pub fn flush(self: *Kivi) !void {
        try self.file.sync(self.io);
    }

    pub fn putTyped(self: *Kivi, key: []const u8, value: anytype) !void {
        const json = try std.json.Stringify.valueAlloc(self.gpa, value, .{});
        defer self.gpa.free(json);
        try self.put(key, json);
    }

    pub fn getTyped(self: *Kivi, comptime T: type, a: std.mem.Allocator, key: []const u8) !?std.json.Parsed(T) {
        const json = (try self.get(self.gpa, key)) orelse return null;
        defer self.gpa.free(json);
        return try std.json.parseFromSlice(T, a, json, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        });
    }
};

const t = std.testing;
const db_name = "data.db";

fn openDb(dir: std.Io.Dir) !Kivi {
    return Kivi.open(t.allocator, t.io, dir, db_name);
}

fn expectValue(db: *Kivi, key: []const u8, expected: []const u8) !void {
    const value = (try db.get(t.allocator, key)) orelse return error.KeyMissing;
    defer t.allocator.free(value);
    try t.expectEqualSlices(u8, expected, value);
}

fn expectMissing(db: *Kivi, key: []const u8) !void {
    const value = try db.get(t.allocator, key);
    defer if (value) |v| t.allocator.free(v);
    try t.expect(value == null);
}

fn recordLen(key: []const u8, value: []const u8) u64 {
    return header_len + key.len + value.len;
}

fn writeRaw(dir: std.Io.Dir, bytes: []const u8) !void {
    const file = try dir.createFile(t.io, db_name, .{});
    defer file.close(t.io);
    try file.writePositionalAll(t.io, bytes, 0);
}

fn flipByte(db: *Kivi, offset: u64) !void {
    var b: [1]u8 = undefined;
    _ = try db.file.readPositionalAll(t.io, &b, offset);
    b[0] ^= 0xFF;
    try db.file.writePositionalAll(t.io, &b, offset);
}

test "open: new database contains only the magic" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    defer db.close();
    try t.expectEqual(magic.len, db.end);
    try t.expectEqual(magic.len, try db.file.length(t.io));
    try t.expectEqual(0, db.keydir.count());
}

test "open: rejects wrong magic and leaves the file untouched" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try writeRaw(tmp.dir, "NOPE and some data");
    try t.expectError(error.Invalid, openDb(tmp.dir));
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("NOPE and some data", try tmp.dir.readFile(t.io, db_name, &buf));
}

test "open: rejects a file shorter than the magic" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try writeRaw(tmp.dir, "KI");
    try t.expectError(error.Invalid, openDb(tmp.dir));
}

test "get and del: missing key" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    defer db.close();
    try expectMissing(&db, "nope");
    try t.expect(!try db.del("nope"));
    try t.expectEqual(magic.len, db.end);
}

test "put: stores the value and advances end" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    defer db.close();
    try db.put("name", "nikola");
    try expectValue(&db, "name", "nikola");
    try t.expectEqual(magic.len + recordLen("name", "nikola"), db.end);
    try t.expectEqual(db.end, try db.file.length(t.io));
}

test "put: binary data, empty key and empty value survive reopen" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var db = try openDb(tmp.dir);
        defer db.close();
        try db.put("\x00\xff", "\x00\x01\x00\xfe");
        try db.put("", "empty key");
        try db.put("empty value", "");
    }
    var db = try openDb(tmp.dir);
    defer db.close();
    try expectValue(&db, "\x00\xff", "\x00\x01\x00\xfe");
    try expectValue(&db, "", "empty key");
    try expectValue(&db, "empty value", "");
}

test "put: size limits are inclusive and a rejected put writes nothing" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    defer db.close();
    const big = try t.allocator.alloc(u8, max_value_size + 1);
    defer t.allocator.free(big);
    @memset(big, 'x');

    try t.expectError(error.TooLarge, db.put("k", big));
    try t.expectError(error.TooLarge, db.put(big[0 .. max_key_size + 1], "v"));
    try t.expectEqual(magic.len, try db.file.length(t.io));

    try db.put("k", big[0..max_value_size]);
    try db.put(big[0..max_key_size], "v");
    try expectValue(&db, "k", big[0..max_value_size]);
    try expectValue(&db, big[0..max_key_size], "v");
}

test "put: the last write wins, also after reopen" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var db = try openDb(tmp.dir);
        defer db.close();
        try db.put("a", "first");
        try db.put("a", "2");
        try db.put("a", "the third one");
        try expectValue(&db, "a", "the third one");
    }
    var db = try openDb(tmp.dir);
    defer db.close();
    try t.expectEqual(1, db.keydir.count());
    try expectValue(&db, "a", "the third one");
}

test "del: removes only that key, stays removed after reopen, key can return" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var db = try openDb(tmp.dir);
        defer db.close();
        try db.put("a", "1");
        try db.put("b", "2");
        const before = db.end;
        try t.expect(try db.del("a"));
        try t.expect(!try db.del("a"));
        try t.expectEqual(before + recordLen("a", ""), db.end);
    }
    {
        var db = try openDb(tmp.dir);
        defer db.close();
        try expectMissing(&db, "a");
        try expectValue(&db, "b", "2");
        try db.put("a", "again");
    }
    var db = try openDb(tmp.dir);
    defer db.close();
    try expectValue(&db, "a", "again");
}

test "recovery: a tail cut at any byte keeps the earlier records" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const first_end = magic.len + recordLen("a", "1");
    const full_end = first_end + recordLen("bb", "22");

    var cut: u64 = first_end;
    while (cut < full_end) : (cut += 1) {
        {
            var db = try openDb(tmp.dir);
            defer db.close();
            try db.put("a", "1");
            try db.put("bb", "22");
            try db.file.setLength(t.io, cut);
        }
        {
            var db = try openDb(tmp.dir);
            defer db.close();
            try t.expectEqual(first_end, db.end);
            try t.expectEqual(first_end, try db.file.length(t.io));
            try expectValue(&db, "a", "1");
            try expectMissing(&db, "bb");
        }
        try tmp.dir.deleteFile(t.io, db_name);
    }
}

test "recovery: a damaged last record is dropped" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var db = try openDb(tmp.dir);
        defer db.close();
        try db.put("a", "1");
        try db.put("b", "2");
        try flipByte(&db, db.end - 1);
    }
    var db = try openDb(tmp.dir);
    defer db.close();
    try expectValue(&db, "a", "1");
    try expectMissing(&db, "b");
}

test "corruption: damage before the last record fails open without truncating" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var end: u64 = 0;
    {
        var db = try openDb(tmp.dir);
        defer db.close();
        try db.put("a", "1");
        try db.put("b", "2");
        end = db.end;
        try flipByte(&db, magic.len + header_len + 1); // value of "a"
    }
    try t.expectError(error.Corrupted, openDb(tmp.dir));
    const stat = try tmp.dir.statFile(t.io, db_name, .{});
    try t.expectEqual(end, stat.size);
}

// test "corruption: get detects damage that happened after open" {
//     var tmp = t.tmpDir(.{});
//     defer tmp.cleanup();
//     var db = try openDb(tmp.dir);
//     defer db.close();
//     try db.put("a", "1");
//     try flipByte(&db, db.end - 1);
//     try t.expectError(error.Corrupted, db.get(t.allocator, "a"));
//     try db.file.setLength(t.io, db.end - 1);
//     try t.expectError(error.Corrupted, db.get(t.allocator, "a"));
// }

test "out of memory: a failed put is rolled back" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    defer db.close();
    try db.put("a", "1");
    const before = db.end;

    for (0..2) |fail_index| { // key copy, then hash map growth
        var fresh = try Kivi.open(t.allocator, t.io, tmp.dir, "empty.db");
        defer fresh.close();
        var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = fail_index });
        fresh.gpa = failing.allocator();
        defer fresh.gpa = t.allocator;
        try t.expectError(error.OutOfMemory, fresh.put("b", "2"));
        try t.expectEqual(magic.len, fresh.end);
        try t.expectEqual(magic.len, try fresh.file.length(t.io));
    }
    try t.expectEqual(before, db.end);
}

fn openAndClose(gpa: std.mem.Allocator, dir: std.Io.Dir) !void {
    var db = try Kivi.open(gpa, t.io, dir, db_name);
    db.close();
}

test "out of memory: open does not leak or damage the file" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var db = try openDb(tmp.dir);
        defer db.close();
        try db.put("a", "1");
        try db.put("b", "2");
        _ = try db.del("a");
    }
    try t.checkAllAllocationFailures(t.allocator, openAndClose, .{tmp.dir});
    var db = try openDb(tmp.dir);
    defer db.close();
    try expectValue(&db, "b", "2");
}

test "random operations match an in-memory model" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    defer db.close();

    const keys = [_][]const u8{ "a", "b", "c", "stats:1", "stash:1" };
    const values = [_][]const u8{ "", "x", "hello", "0123456789" };
    var model = @as([keys.len]?[]const u8, @splat(null));

    var prng = std.Random.DefaultPrng.init(1234);
    const random = prng.random();

    for (0..300) |step| {
        const k = random.uintLessThan(usize, keys.len);
        if (random.boolean()) {
            const v = values[random.uintLessThan(usize, values.len)];
            try db.put(keys[k], v);
            model[k] = v;
        } else {
            try t.expectEqual(model[k] != null, try db.del(keys[k]));
            model[k] = null;
        }
        if (step % 50 == 49) {
            db.close();
            db = try openDb(tmp.dir);
        }
        for (keys, model) |key, expected| {
            if (expected) |v| try expectValue(&db, key, v) else try expectMissing(&db, key);
        }
    }
}

// typed tests

const Color = enum { red, green, blue };
const Weapon = struct { name: []const u8, damage: u16, level: u8 = 1 };
const Item = union(enum) { coin: u32, weapon: Weapon };
const Player = struct {
    name: []const u8,
    hp: i32,
    speed: f32,
    alive: bool,
    color: Color,
    clan: ?[]const u8,
    scores: []const u32,
    stash: []const Item,
    position: [2]i16,
};

const sample: Player = .{
    .name = "pero",
    .hp = -5,
    .speed = 1.5,
    .alive = true,
    .color = .blue,
    .clan = null,
    .scores = &.{ 1, 2, 3 },
    .stash = &.{ .{ .coin = 50 }, .{ .weapon = .{ .name = "shotgun", .damage = 40 } } },
    .position = .{ -10, 20 },
};

fn expectTyped(db: *Kivi, key: []const u8, expected: anytype) !void {
    const parsed = (try db.getTyped(@TypeOf(expected), t.allocator, key)) orelse return error.KeyMissing;
    defer parsed.deinit();
    try t.expectEqualDeep(expected, parsed.value);
}

test "typed: nested struct round trip, also after reopen" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var db = try openDb(tmp.dir);
        defer db.close();
        try db.putTyped("p", sample);
        try expectTyped(&db, "p", sample);
    }
    var db = try openDb(tmp.dir);
    defer db.close();
    try expectTyped(&db, "p", sample);
}

test "typed: plain values that are not structs" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    defer db.close();
    try db.putTyped("int", @as(u64, std.math.maxInt(u64)));
    try db.putTyped("neg", @as(i64, std.math.minInt(i64)));
    try db.putTyped("bool", false);
    try db.putTyped("list", @as([]const u8, "abc"));
    try expectTyped(&db, "int", @as(u64, std.math.maxInt(u64)));
    try expectTyped(&db, "neg", @as(i64, std.math.minInt(i64)));
    try expectTyped(&db, "bool", false);
    try expectTyped(&db, "list", @as([]const u8, "abc"));
}

test "typed: empty, escaped, unicode and non UTF-8 strings" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    defer db.close();
    const S = struct { s: []const u8 };
    const cases = [_][]const u8{ "", "\"quoted\"\\\n\t", "čćžšđ 🧟", "\x00\x01", "\xff\xfe" };
    for (cases) |s| {
        try db.putTyped("s", S{ .s = s });
        try expectTyped(&db, "s", S{ .s = s });
    }
}

test "typed: value is stored as JSON and raw JSON can be read typed" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    defer db.close();
    const S = struct { a: u8, b: ?u8 };
    try db.putTyped("k", S{ .a = 1, .b = null });
    try expectValue(&db, "k", "{\"a\":1,\"b\":null}");
    try db.put("raw", "{ \"b\": 2, \"a\": 3 }");
    try expectTyped(&db, "raw", S{ .a = 3, .b = 2 });
}

test "typed: missing and deleted keys return null" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    defer db.close();
    try t.expect((try db.getTyped(Weapon, t.allocator, "w")) == null);
    try db.putTyped("w", Weapon{ .name = "pistol", .damage = 10 });
    try t.expect(try db.del("w"));
    try t.expect((try db.getTyped(Weapon, t.allocator, "w")) == null);
}

test "typed: overwrite wins and parsed result stays valid after close" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    try db.putTyped("w", Weapon{ .name = "pistol", .damage = 10 });
    const old = (try db.getTyped(Weapon, t.allocator, "w")).?;
    defer old.deinit();
    try db.putTyped("w", Weapon{ .name = "rifle", .damage = 30, .level = 2 });
    const new = (try db.getTyped(Weapon, t.allocator, "w")).?;
    defer new.deinit();
    db.close();
    try t.expectEqualStrings("pistol", old.value.name);
    try t.expectEqualStrings("rifle", new.value.name);
    try t.expectEqual(2, new.value.level);
}

test "typed: schema changes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    defer db.close();
    try db.put("k", "{\"name\":\"axe\",\"damage\":5,\"removed\":{\"x\":[1,2]}}");
    // unknown field is ignored, missing field takes its default
    try expectTyped(&db, "k", Weapon{ .name = "axe", .damage = 5, .level = 1 });
    // missing field without a default is an error
    const Strict = struct { name: []const u8, ammo: u32 };
    try t.expectError(error.MissingField, db.getTyped(Strict, t.allocator, "k"));
}

test "typed: bad data returns an error and keeps the record" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    defer db.close();
    const S = struct { n: u8 };

    try db.put("k", "not json");
    try t.expectError(error.SyntaxError, db.getTyped(S, t.allocator, "k"));
    try db.put("k", "{\"n\":");
    try t.expectError(error.UnexpectedEndOfInput, db.getTyped(S, t.allocator, "k"));
    try db.put("k", "{\"n\":300}");
    try t.expectError(error.Overflow, db.getTyped(S, t.allocator, "k"));
    try db.put("k", "[1]");
    try t.expectError(error.UnexpectedToken, db.getTyped(S, t.allocator, "k"));
    try expectValue(&db, "k", "[1]");
}

test "typed: too large value writes nothing" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var db = try openDb(tmp.dir);
    defer db.close();
    const big = try t.allocator.alloc(u8, max_value_size);
    defer t.allocator.free(big);
    @memset(big, 'x');
    // the two quotes push the JSON over the limit
    try t.expectError(error.TooLarge, db.putTyped("k", @as([]const u8, big)));
    try t.expectEqual(magic.len, db.end);
}

fn typedRoundTrip(gpa: std.mem.Allocator, dir: std.Io.Dir) !void {
    var db = try Kivi.open(gpa, t.io, dir, db_name);
    defer db.close();
    try db.putTyped("p", sample);
    const parsed = (try db.getTyped(Player, gpa, "p")).?;
    parsed.deinit();
}

test "typed: out of memory does not leak" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try t.checkAllAllocationFailures(t.allocator, typedRoundTrip, .{tmp.dir});
}

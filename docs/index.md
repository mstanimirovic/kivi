---
layout: home
---

# Kivi

Kivi is a small embedded key-value store written in Zig (0.17.1). It follows the Bitcask model: one append-only file on disk and a hash map of all keys in memory. I built it for a NoSQL course, to be the storage of a multiplayer 2D zombie extraction game where the server is the only source of truth.

## Philosophy

- **Simple over clever.** One file, one record format, no background threads.
- **Append only.** Old data is never overwritten. An update or delete is a new record at the end.
- **The caller owns the decisions.** The library does not log, and it only syncs to disk when you ask.

## Use cases

Good for player stats, settings, stash and loadout, and match replays. Keys are grouped by prefix (`stats:1`, `stash:1`), which is only a naming convention.

Not good for range queries, searching by value, more keys than fit in RAM, or access from many threads.

## Usage

```zig
const std = @import("std");
const Kivi = @import("kivi").Kivi;

const Stats = struct { name: []const u8, kills: u32 = 0 };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var db = try Kivi.open(gpa, init.io, std.Io.Dir.cwd(), "data.db");
    defer db.close();

    try db.put("motd", "hello");
    if (try db.get(gpa, "motd")) |value| {
        defer gpa.free(value);
        std.log.info("{s}", .{value});
    }

    try db.putTyped("stats:1", Stats{ .name = "pero", .kills = 3 });
    if (try db.getTyped(Stats, gpa, "stats:1")) |parsed| {
        defer parsed.deinit();
        std.log.info("{d}", .{parsed.value.kills});
    }

    _ = try db.del("motd");
    try db.flush();
}
```

## API

| Function | What it does |
|---|---|
| `open(gpa, io, dir, path) !Kivi` | Opens or creates the file, checks the magic, rebuilds the index. |
| `close()` | Frees the index and closes the file. Does **not** flush. |
| `put(key, value) !void` | Appends a record. Replaces any older value. |
| `get(a, key) !?[]u8` | Returns a copy of the value, or `null`. Free it with `a`. |
| `del(key) !bool` | Appends a tombstone. Returns `false` if the key did not exist. |
| `putTyped(key, value) !void` | Serializes `value` to JSON, then calls `put`. |
| `getTyped(T, a, key) !?std.json.Parsed(T)` | Parses the value into `T`. Call `deinit()` on the result. |
| `flush() !void` | fsync. Data written before it survives a power loss. |

Limits: key up to 65535 bytes, value up to 1 MiB (for typed values this is the JSON size). Keys and values are raw bytes.

In `getTyped`, unknown JSON fields are ignored and missing fields take their default value. A missing field without a default is an error, so give new fields a default.

### Errors

| Error | Meaning |
|---|---|
| `Invalid` | The file does not start with the magic, so it is not a Kivi database. |
| `Corrupted` | Bad checksum in the middle of the file (`open`), or the file is shorter than expected (`get`). |
| `TooLarge` | Key or value is over the limit. Nothing is written. |

I/O, allocation and JSON errors are passed to the caller unchanged. A missing key is not an error.

## File format

The file starts with the 4 bytes `KIVI`, followed by records. All integers are little endian.

```
| crc: u32 | key_len: u32 | val_len: u32 | key | value |
```

- `crc` is CRC32 over everything after it.
- `val_len = 0xFFFFFFFF` marks a tombstone, which has no value bytes.

```
put a=1, put a=2, del a

KIVI [a=1] [a=2] [a=tombstone]
```

## Internals

```mermaid
flowchart LR
    App -->|put, del| Log[(data.db)]
    App -->|put, del| Dir[keydir in RAM]
    App -->|get| Dir
    Dir -->|offset and length| Log
```

The `Kivi` struct holds the allocator, the `Io` instance, the file, `end` (where the next record goes) and `keydir`:

```
keydir: key -> { val_offset, val_len }
```

`val_offset` points at the first byte of the value, not at the record header. The map owns its own copy of every key.

### Writing

```mermaid
sequenceDiagram
    participant C as Caller
    participant K as Kivi
    participant F as File
    C->>K: put(key, value)
    K->>K: build record and CRC in one buffer
    K->>F: write at end
    K->>K: update keydir, move end
    K-->>C: ok
```

If the write or the index update fails, the file is truncated back to the old `end`, so disk and memory stay the same. `del` works the same way with a tombstone, then removes the key from `keydir`.

### Reading

`get` looks up the key and does one positional read of `val_len` bytes at `val_offset`. It does **not** check the CRC. This keeps reads fast, but damage that happens after `open` is not detected.

`getTyped` calls `get` and parses the JSON. Strings in the result are copied into the arena of `Parsed(T)`.

### Opening and recovery

`open` reads every record from the start and replays it into `keydir`.

```mermaid
flowchart TD
    A[next record] --> B{fits in the file?}
    B -- no --> T[truncate here]
    B -- yes --> C{CRC ok?}
    C -- yes --> D[add or remove key] --> A
    C -- no --> E{last record?}
    E -- yes --> T
    E -- no --> X[return Corrupted]
```

A half written record at the end (crash during a write) is cut off. Damage before the end stops `open` and leaves the file as it is.

## Durability

`put` and `del` hand data to the operating system without fsync. It normally survives a process crash, but not a power loss. Call `flush` after important writes, for example after an extraction, and before shutdown.

## Build

```
zig build test                        # tests
zig build bench -Doptimize=fast       # benchmarks
zig build -Doptimize=fast             # static library
```

To use it from another Zig project, import the `kivi` module.

The benchmark measures `put`, `get` and `del` in ns/op for several record counts and sizes. It does not call `flush`, and reads mostly come from the OS page cache.

## Known limitations

- No compaction, so the file only grows.
- All keys must fit in RAM, and startup time grows with file size.
- Not thread safe.
- A damaged length field can look like an unfinished tail, and valid records after it get truncated. A separate header CRC would fix this.
- No transactions across several keys.

## Possible next steps

Batch writes, sync policies (always, interval, never), compaction with hint files, and a small Lisp-like query language over key prefixes.

<script src="https://cdn.jsdelivr.net/npm/pele@1/dist/pele.global.js"></script>
<script>
  for (const code of document.querySelectorAll("code.language-mermaid")) {
    const div = document.createElement("div");
    const source = code.textContent;
    code.closest("pre").replaceWith(div);
    pele.mount(div, source);
  }
</script>

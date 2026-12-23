---
layout: home
---

<img id="logo" src="assets/logo.svg" alt="Kivi logo" width="128">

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

## Benchmarks

Measured with Zig 0.17.1. All numbers are nanoseconds per operation (ns/op), lower is better. Each row starts from an empty database. `get` and `del` visit keys in random order.

`put` and `del` do **not** call `flush`, and `get` mostly reads from the OS page cache, so these numbers show the cost of the library and system calls, not of the disk.

### ReleaseFast (`-Doptimize=fast`)

| Entries | Key | Value | Put | Get | Delete |
|--------:|----:|------:|----:|----:|-------:|
| 1,000 | 10 B | 100 B | 7,032 | 957 | 5,019 |
| 1,000 | 100 B | 1 KB | 10,001 | 1,065 | 3,285 |
| 1,000 | 1 KB | 10 KB | 36,331 | 1,145 | 4,330 |
| 10,000 | 10 B | 100 B | 1,746 | 388 | 1,378 |
| 10,000 | 100 B | 1 KB | 3,902 | 488 | 1,540 |
| 10,000 | 1 KB | 10 KB | 22,996 | 1,384 | 3,817 |
| 100,000 | 10 B | 100 B | 1,640 | 415 | 1,390 |
| 100,000 | 100 B | 1 KB | 3,795 | 736 | 1,712 |
| 100,000 | 1 KB | 10 KB | 23,722 | 1,682 | 3,986 |
| 1,000,000 | 10 B | 100 B | 1,774 | 648 | 1,983 |
| 1,000,000 | 100 B | 1 KB | 3,762 | 963 | 2,050 |

### What the numbers show

- `put` cost grows mostly with record size, since the record is copied, checksummed and written.
- `get` stays under 2 us in ReleaseFast. It does one read and no CRC check.
- `del` writes only the key, so value size matters much less than for `put`.
- From 10,000 to 1,000,000 entries `put` stays almost flat. `get` gets slower, probably because the index no longer fits in the CPU cache.
- The 1,000 entry runs have slower `put` and `del`. My guess is warm-up cost spread over few operations, but I have not verified it.
- ReleaseSmall is close to ReleaseFast for small records, but for 10 KB values it is noticeably slower (about 1.5x for `put`).
- Debug is much slower for large records (`get` up to about 15x), so it should not be used for measuring.

<details markdown="1">
<summary>ReleaseSmall (-Doptimize=small)</summary>

| Entries | Key | Value | Put | Get | Delete |
|--------:|----:|------:|----:|----:|-------:|
| 1,000 | 10 B | 100 B | 6,965 | 1,017 | 4,752 |
| 1,000 | 100 B | 1 KB | 12,879 | 1,450 | 4,129 |
| 1,000 | 1 KB | 10 KB | 49,299 | 3,732 | 10,269 |
| 10,000 | 10 B | 100 B | 1,810 | 376 | 1,609 |
| 10,000 | 100 B | 1 KB | 5,156 | 781 | 2,276 |
| 10,000 | 1 KB | 10 KB | 36,040 | 3,722 | 9,863 |
| 100,000 | 10 B | 100 B | 1,859 | 439 | 1,494 |
| 100,000 | 100 B | 1 KB | 5,238 | 1,009 | 2,546 |
| 100,000 | 1 KB | 10 KB | 35,432 | 3,921 | 10,060 |
| 1,000,000 | 10 B | 100 B | 1,977 | 655 | 1,887 |
| 1,000,000 | 100 B | 1 KB | 5,458 | 1,223 | 2,980 |

</details>

<details markdown="1">
<summary>Debug</summary>

| Entries | Key | Value | Put | Get | Delete |
|--------:|----:|------:|----:|----:|-------:|
| 1,000 | 10 B | 100 B | 6,723 | 2,043 | 4,749 |
| 1,000 | 100 B | 1 KB | 13,790 | 4,501 | 8,389 |
| 1,000 | 1 KB | 10 KB | 62,987 | 23,240 | 39,197 |
| 10,000 | 10 B | 100 B | 3,060 | 1,028 | 2,615 |
| 10,000 | 100 B | 1 KB | 8,805 | 3,388 | 6,599 |
| 10,000 | 1 KB | 10 KB | 60,403 | 23,752 | 39,790 |
| 100,000 | 10 B | 100 B | 3,177 | 1,267 | 2,869 |
| 100,000 | 100 B | 1 KB | 8,781 | 3,620 | 6,998 |
| 100,000 | 1 KB | 10 KB | 60,396 | 24,933 | 41,314 |
| 1,000,000 | 10 B | 100 B | 3,443 | 1,468 | 3,407 |
| 1,000,000 | 100 B | 1 KB | 9,274 | 3,856 | 7,421 |

</details>

## Known limitations

- No compaction, so the file only grows.
- All keys must fit in RAM, and startup time grows with file size.
- Not thread safe.
- A damaged length field can look like an unfinished tail, and valid records after it get truncated. A separate header CRC would fix this.
- No transactions across several keys.

## Possible next steps

Batch writes, sync policies (always, interval, never), compaction with hint files, and a small Lisp-like query language over key prefixes.

<style>
  /* boje se pišu za svetlu temu, u tamnoj ih tema invertuje */
  pre, .highlight, pre code {
    background: #fff !important;
    color: #000 !important;
  }
  pre {
    border: 1px solid #999;
    border-radius: 8px;
    padding: 1rem;
    overflow-x: auto;
    white-space: pre;
    line-height: 1.5;
  }
  .highlight pre { margin: 0; }
  pre code { border: 0; padding: 0; white-space: pre; }

  /* kod unutar rečenice */
  :not(pre) > code {
    background: #f0f0f0 !important;
    color: #000 !important;
    border: 1px solid #bbb;
    border-radius: 4px;
    padding: 0 0.25em;
  }

  .highlight .k, .highlight .kd, .highlight .kr { color: #a40e26; font-weight: bold; }
  .highlight .kc, .highlight .kt { color: #6f2dbd; }
  .highlight .s, .highlight .s1, .highlight .s2,
  .highlight .sr, .highlight .se { color: #05601f; }
  .highlight .c, .highlight .c1, .highlight .cm,
  .highlight .cd { color: #57606a; font-style: italic; }
  .highlight .m, .highlight .mi, .highlight .mf, .highlight .mh { color: #0043a8; }
  .highlight .nf, .highlight .nb { color: #7a3e00; }

  @media (prefers-color-scheme: dark) {
    pre, :not(pre) > code { filter: hue-rotate(180deg); }
  }

  #logo { display: block; margin: 1rem auto; }
</style>

<script src="https://cdn.jsdelivr.net/npm/pele@1/dist/pele.global.js"></script>
<script>
  for (const code of document.querySelectorAll("code.language-mermaid")) {
    const div = document.createElement("div");
    const source = code.textContent;
    code.closest("pre").replaceWith(div);
    pele.mount(div, source);
  }
  
  const logo = document.getElementById("logo");
  (document.querySelector(".w") || document.body).prepend(logo);
</script>

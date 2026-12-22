 <!--<div align="center">
  <img src="assets/icon.svg" alt="Kivi icon" width="128" />
</div>-->

## Kivi

**Kivi** is a lightweight, Bitcask-inspired key-value database written in [Zig](https://ziglang.org/).

It uses an append-only data file to store records sequentially, while maintaining an in-memory hash map (key directory) for fast lookups.

## Features

- Append-only storage architecture.
- In-memory hash map for efficient key lookups.
- CRC32 checksums for record integrity.
- Tombstone records for deletions.
- Automatic recovery and index reconstruction on startup.
- Detection and truncation of incomplete or corrupted trailing records.
- Configurable memory allocation through Zig allocators.
- Explicit file synchronization with `flush()`.

## Usage

### Key-Value API

```zig
const std = @import("std");
const Kivi = @import("kivi").Kivi;

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    const dir = std.Io.Dir.cwd();
    var db = try Kivi.open(allocator, io, dir, "kivi.db");
    defer db.close();

    // Store a value
    try db.put("name", "Kivi");

    // Retrieve a value
    if (try db.get(allocator, "name")) |value| {
        defer allocator.free(value);
        std.debug.print("{s}\n", .{value});
    }

    // Delete a key
    _ = try db.del("name");

    // Sync pending writes to disk
    try db.flush();
}
```

## Benchmarks

Benchmarks were executed using Zig 0.17.1.

All results are expressed in **nanoseconds per operation (ns/op)**. Lower values indicate better performance.

### ReleaseFast (`-Doptimize=fast`)

| Entries | Key Size | Value Size | Put | Get | Delete |
|--------:|---------:|-----------:|----:|----:|-------:|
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

### Debug

| Entries | Key Size | Value Size | Put | Get | Delete |
|--------:|---------:|-----------:|----:|----:|-------:|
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

### ReleaseSmall (`-Doptimize=small`)

| Entries | Key Size | Value Size | Put | Get | Delete |
|--------:|---------:|-----------:|----:|----:|-------:|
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

### Running benchmarks

```bash
zig build bench
zig build bench -Doptimize=fast
zig build bench -Doptimize=small
```

## Status

Kivi is an experimental project and is not intended for production use yet.

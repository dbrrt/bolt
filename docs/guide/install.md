---
title: Install
description: Zig 0.16.0, a fetch, and a build.zig import.
icon: download
order: 20
---

## Requirements

| Requirement | What you need |
| --- | --- |
| Zig | `0.16.0` |
| `libc` | Linked for sockets, kqueue, and pthreads |
| Other C libraries | None. HTTP/3 uses `std.crypto` |

## Fetch the package

```bash
zig fetch --save git+https://github.com/dbrrt/bolt.git
```

## Add it to build.zig

```zig build.zig
const bolt_dep = b.dependency("bolt", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("bolt", bolt_dep.module("bolt"));
```

## Use a local path

A checkout can point at a directory instead of a fetch.

```zig build.zig.zon
.bolt = .{ .path = "../bolt" },
```

---
title: Protobuf
description: proto fields, decode, and encode.
icon: binary
order: 170
---

List each field in `proto`. `decode` fills the struct. `encode` writes your buffer.

```zig
const Hello = struct {
    name: []const u8 = "",
    id: i32 = 0,
    pub const proto = .{
        bolt.protobuf.string("name", 1),
        bolt.protobuf.int32("id", 2),
    };
};

var msg: Hello = .{};
try bolt.protobuf.decode(Hello, body, &msg);
const n = try bolt.protobuf.encode(Hello, &msg, buf);
```

`string` and `bytes` alias that input. Unknown fields are skipped. Zeros and empty text stay out. A short buffer is `error.NoSpace`.

| Helper | Zig type |
| --- | --- |
| `string`, `bytes` | `[]const u8` |
| `boolean` | `bool` |
| `int32`, `sint32`, `sfixed32` | `i32` |
| `int64`, `sint64`, `sfixed64` | `i64` |
| `uint32`, `fixed32` | `u32` |
| `uint64`, `fixed64` | `u64` |
| `float` | `f32` |
| `double` | `f64` |
| `message` | `struct` with `proto` |

Numbers start at 1. A nested message has its own `proto`. A packed list is `Reader.next`, then `VarintList`, `Fixed32List`, or `Fixed64List`.

`repeated` takes a slice. Point it at your buffer before `decode`. After `decode` the length is the item count. A longer list is `error.NoSpace`. `optional` is `?T`. `null` omits the field. A present zero is written. `oneof` is a union with a `none` member. `map` is a slice of entries with `key` and `value`.

`proto_gen.writeZig` reads a proto3 file and writes Zig source with a `proto` list.

---
title: bolt
description: HTTP/1.1, HTTP/2, HTTP/3, and gRPC from one handler, in Zig.
lang: Zig
order: 0
---

One handler answers HTTP/1.1, HTTP/2, HTTP/3, and gRPC.

The [guide](/bolt/guide/) installs the package and walks the handler, the examples, and the protocols. The [reference](/bolt/reference/) lists the types.

```bash
zig fetch --save git+https://github.com/dbrrt/bolt.git
```

A child repository is listed in `docs/children.json`. The portfolio build fetches that repository and publishes its `docs` directory under this one, at `/bolt/<id>/`.

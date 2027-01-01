---
title: Server
description: Server.init takes the address, the port, and the handler.
icon: server
order: 90
---

`Server.init` takes the address, the port, and the handler. `run` listens until `stop`. A bad address, a port in use, or a limit that is not implemented (`error.Unsupported`) keeps the server from starting.

The handler is `fn handle(req: *const bolt.Request, resp: *bolt.Response) void`.

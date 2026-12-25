---
title: Server
description: Server.init takes the address, the port, and the handler.
icon: server
order: 90
---

`Server.init` takes the address, the port, and the handler. `run` listens until `stop`. A bad address, or a port in use, keeps the server from starting.

The handler is `fn handle(req: *const bolt.Request, resp: *bolt.Response) void`.

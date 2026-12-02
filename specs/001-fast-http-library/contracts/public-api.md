# Contract: Public API

The library exposes one server and one handler shape. Names below are the contract; the implementation may place them in `src/root.zig` as long as the behavior matches. This document does not include handler bodies or the event loop.

## Server

A service author constructs a server, starts it, and gets their handler called once per accepted request that passed framing.

| Operation | Behavior |
|-----------|----------|
| Create | Takes a listen address, a port, and optional limits. Defaults are header limit 8,192, body limit 1,048,576, idle limit 60 seconds, worker count equal to the number of cores |
| Listen | Binds every worker with `SO_REUSEPORT` when the platform supports it. Returns an error if the port cannot be bound. Does not accept yet |
| Run | Blocks the calling thread and runs the workers until a fatal listener error. Each accepted, well-formed request calls the handler on the worker that owns the connection |
| Stop | Stops accepting, finishes or drops in-flight connections, and returns from run |

Limits passed at creation replace the defaults for that server. A limit above the published defaults is allowed for a private server and is not allowed for a ranking run (see [ranking.md](./ranking.md)).

## Handler

```text
fn handle(request, response) void
```

- Called only for a request that already passed [framing.md](./framing.md).
- `request` method is `GET`, `HEAD`, or `POST`.
- `request.body` is the full payload, or empty. It is not chunk framing.
- Header lookup is case-insensitive and returns the first value, or absence.
- The handler sets `response.status`, up to 32 extra headers, `response.body`, and optionally `response.close`.
- Slices in the request are invalid after the handler returns. The handler must copy anything it wants to keep.
- The handler must not retain `response.body`'s destination. It either points `response.body` at bytes that live until the response is written (static storage or the request buffer) or writes into the connection's write buffer through the response helper and leaves `response.body` pointing there.
- A handler that panics fails that worker. It must not be the way a malformed request is reported. Malformed requests never reach the handler.

## What the library writes for the handler

After the handler returns, the library sends one final response:

- Status line using the handler's status.
- The handler's headers, in the order set.
- `Content-Length` from the body length. For `HEAD`, the length is the length of `response.body` and the body bytes are not written.
- `Connection: close` when the request is HTTP/1.0, the request asked to close, the handler set `close`, or the server is rejecting. Otherwise `Connection: keep-alive`.
- The body bytes, except for `HEAD`.

The handler does not write the status line or `Content-Length`.

## Errors the author sees

| Condition | Result |
|-----------|--------|
| Bind failure | Create or listen returns an error. No handler call |
| 33rd response header | The response helper fails before the response is sent. The connection closes |
| Handler points `body` at memory that does not outlive the write | Undefined for the author. The contract requires the bytes to stay live until the library finishes the send. The quickstart uses static bytes and the write buffer only |

Request-level failures in [framing.md](./framing.md) are answered by the library. They are not handler errors.

## Out of this contract

Encrypted HTTP, HTTP/2, HTTP/3, a client, WebSocket, routing, and middleware. A second handler shape (async callback, channel, or completion object) is a break of this contract.

---
title: Response
description: html, json, streams, WebSocket, and gRPC messages.
icon: arrow-up-from-line
order: 110
---

`resp.html` sets the page. `resp.json` writes the value. A value that does not fit is `error.NoSpaceLeft` and the body stays empty.

`resp.setStream` sends up to 8 caller-owned chunks. HTTP/1.1 writes chunked encoding. HTTP/2 and HTTP/3 write one DATA frame per chunk. `HEAD` sends no body.

`resp.setGrpcMessages` writes an ordered list of gRPC response messages. The handler returns once. An empty list is a stream of zero messages. More than 32 messages, or a payload past `max_body_len`, sets trailer status 8.

`resp.acceptWebSocket` completes an HTTP/1.1 upgrade. Pass `Sec-WebSocket-Key`. Status becomes 101. The next frames on that connection reach the same handler.

`resp.setTrailer` adds up to 8 trailers on a chunked response. `resp.applyRange` answers one `Range: bytes=` request. `resp.sse` sends `text/event-stream`. `resp.earlyHints` sends status 103 before the final response.

Header values and `resp.body` must stay valid until the reply is copied.

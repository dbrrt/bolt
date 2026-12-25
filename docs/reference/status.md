---
title: Status
description: Statuses for a request the server rejects.
icon: circle-alert
order: 160
---

Rejected requests use these statuses.

| Status | When |
| --- | --- |
| 400 | Not one HTTP message |
| 404 | Unknown path |
| 405 | Method |
| 413 | Body |
| 417 | Expectation |
| 431 | Headers |

A gRPC call that is missing `te: trailers` on HTTP/2 is 400 and does not run the handler. A gRPC framing failure keeps transport status 200 and sets the trailer `grpc-status` to 8 or 13.

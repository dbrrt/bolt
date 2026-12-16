---
title: App
description: Middleware, then the routes, as one handler.
order: 140
---

Middleware, then the routes, as one handler.

The first middleware runs first. Call `next` to continue. Return without it to answer now. After the last middleware, the router runs. The benchmark handler does not use this path.

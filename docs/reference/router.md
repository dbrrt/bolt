---
title: Router
description: Comptime routes with parameters and a wildcard.
icon: route
order: 130
---

Comptime routes with `:param` and `*wildcard` segments.

Match order is a static segment, then `:param`, then a trailing `*wildcard`. `HEAD` on a `GET` route runs the `GET` handler. An unknown path is 404. A known path with the wrong method is 405.

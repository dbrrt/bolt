---
title: Request
description: Headers, the path, and the query.
icon: arrow-down-to-line
order: 100
---

`req.header(name)` is case-insensitive. `req.path()` drops the query. `req.query()` is the raw query.

Slices die when the handler returns. Default methods are `GET`, `HEAD`, and `POST`.

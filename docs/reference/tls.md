---
title: TLS
description: TLS 1.3 on the TCP listener.
icon: lock
order: 155
---

Set `.tls = true` and pass `tls_cert_pem` and `tls_key_pem`. The certificate is ECDSA P-256. A missing, non-PEM, or mismatched key keeps the server from starting.

ALPN `h2` selects HTTP/2. Any other ALPN stays HTTP/1.1. Cleartext HTTP/1.1 and HTTP/2 stay available on the same port when the client does not start TLS.

These certificate fields are separate from the HTTP/3 certificate fields.

# Feature Specification: Isolated Transport & HTTP/2 Framing Boundary

**Feature Branch**: `002-transport-and-h2-boundary`  
**Created**: 2026-12-03  
**Status**: Implemented  
**Constitutional Gate**: Complies with Principles I–V and Performance Standards ("New workloads (HTTPS, HTTP/2, HTTP/3, a client API) are out of the claim until they have their own benchmark and conformance suite. They MUST NOT slow the existing claimed workloads.")

## Overview & Goals

Feature `002-transport-and-h2-boundary` establishes the isolated, zero-overhead compile-time transport and RFC 9113 HTTP/2 framing boundary in `src/transport.zig` without adding a single runtime branch, vtable indirection, or extra byte to the `001-fast-http-library` HTTP/1.1 connection state machine.

## Functional Requirements

- **FR-201**: `bolt.transport.CleartextTransport` MUST compile down to direct inline POSIX `read`, `write`, and `writev` syscalls with zero runtime vtable overhead.
- **FR-202**: `bolt.transport.BufferTransport` MUST provide a deterministic, allocation-free in-memory byte stream satisfying the same comptime transport contract for TLS record layer adapters and deterministic protocol testing.
- **FR-203**: `bolt.transport.detectProtocolPreface` MUST classify initial client bytes into `.http_1_x`, `.http_2_preface` (`PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n`), `.tls_client_hello` (`0x16 0x03 ...`), or `.incomplete` without heap allocation.
- **FR-204**: `bolt.transport.FrameHeader` MUST parse and serialize the 9-byte RFC 9113 §4.1 HTTP/2 frame header (`length: u24`, `frame_type: FrameType`, `flags: u8`, `stream_id: u31`, masking the reserved high bit `R` on decode and clearing it on encode) and enforce `default_max_frame_size = 16_384` bounds.
- **FR-205**: Adding `src/transport.zig` MUST NOT regress any `001-fast-http-library` HTTP/1.1 throughput or `p99` latency workload on `zig build rank` or `moon run bench`.

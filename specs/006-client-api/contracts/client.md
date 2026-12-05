# Contract: Client request

Parent: [spec.md](../spec.md). Decisions: [research.md](../research.md).

## One request

| Setup | Result |
|-------|--------|
| HTTP/1.1 server, `GET /plaintext`, buffer large enough | status 200, body `Hello, World!` |
| Cleartext HTTP/2 server, protocol `h2c`, same target | status 200, body `Hello, World!` |
| Protocol `https` or `http3` | `ProtocolUnavailable`, no connect |
| Nothing listening | connection error, no status |
| Peer accepts and sends no bytes until the deadline | `Timeout`, socket closed |
| Body buffer one byte short of the response | `TooLarge`, not a successful short body |
| Response headers over 8,192 decoded bytes | failure, no successful body |
| Status 302 with a location | that status and location, zero follow-up requests |
| `set-cookie` on the first response | second request does not send `cookie` unless the caller set it |
| Second call while the first is running | `Busy` |
| Reuse after `connection: close` | `Closed` |
| Two sequential keep-alive requests | each body matches its target |

## HTTP/2 specifics

The client sends the connection preface, settings, and one request with end-of-stream. It acknowledges peer settings. It sends a connection window update so a short response is not stuck. A goaway or a connection error before headers fails the call with no status. Eight concurrent streams are not part of this contract.

## Privacy of other clients

`h2load` and the HTTP/3 test client are not this API. Documentation names the client in `client.zig` only.

## Server non-regression

Server acceptance tests do not import the client to pass. `zig build rank` is still the four HTTP/1.1 server workloads.

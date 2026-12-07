# Quickstart: Moonrepo Task Runner

No speed claim. `moon run rank` is still `zig build rank`. The three sample tasks are local samples.

Requires moon 2 on `PATH`, plus the Zig 0.16.0 pin and the tools the samples already use. No account.

## 1. The task list

```bash
moon tasks
```

- [ ] The twelve ids in [contracts/tasks.md](./contracts/tasks.md) are listed

## 2. Conformance, unchanged

```bash
moon run test
zig build test
```

- [ ] Both runs agree, pass or fail
- [ ] The moon run is not a cache hit

## 3. Release build reuse

```bash
moon run build-release
moon run build-release
```

Edit one line under `src/` that the binary compiles, then:

```bash
moon run build-release
```

- [ ] The second run reports a reused result and does not invoke `zig`
- [ ] The run after the edit compiles again
- [ ] `zig-out/release/bin/bolt` and `zig-out/release/bin/bolt-bench` exist
- [ ] `moon run build` writes `zig-out/debug/` and does not replace `zig-out/release/`

## 4. Example server

```bash
moon run dev
```

In another terminal: `curl -sS http://127.0.0.1:8080/plaintext` returns `Hello, World!`. Stop the task and confirm the port is free. Repeat with `moon run dev -- 127.0.0.1 9090` and curl that port.

- [ ] Default listen is `127.0.0.1:8080`
- [ ] The override listens on the given address and port
- [ ] Stopping the task frees the port

## 5. One sample argument check

```bash
moon run bench -- abc 0 1
```

- [ ] The task fails before it starts a server

Do not need a full 64-connection sample to accept the task graph. A default `moon run bench` is the check that the five servers still measure under the HTTP/1.1 pass rule. `bench-h2` and `bench-h3` stay available and keep the ports in the contract.

## 6. What this does not check

Remote cache, a Moonbase login, and a CI workflow are out of scope. A green sample is not a ranking claim.

#!/bin/sh
set -eu
set -o pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
cd "$root"
# shellcheck disable=SC1091
. "$root/bench/tasks/args.sh"
load_cargo
sample_args "$@"

echo "HTTP/1.1 local sample. Not a ranking claim." >&2

cc -O3 -std=c11 -Wall -Wextra -Werror -pthread bench/c/server.c -o bench/c/bolt-bench-c
c++ -O3 -std=c++20 -Wall -Wextra -Werror -pthread bench/cpp/server.cpp -o bench/cpp/bolt-bench-cpp
"$CARGO" build --release --quiet --manifest-path bench/rust/Cargo.toml --target-dir bench/rust/target
"$CARGO" build --release --quiet --manifest-path bench/actix/Cargo.toml --target-dir bench/actix/target
(cd bench/fasthttp && go build -o bolt-bench-fasthttp .)
if command -v rebar3 >/dev/null 2>&1; then
    REBAR3=$(command -v rebar3)
elif [ -x /opt/homebrew/bin/rebar3 ]; then
    REBAR3=/opt/homebrew/bin/rebar3
else
    echo "rebar3: not found" >&2
    exit 127
fi
(cd bench/mochiweb && "$REBAR3" compile)
if [ -n "${ZIG17:-}" ] && [ -x "$ZIG17" ]; then
    :
elif [ -x "${HOME}/.proto/tools/zig/0.17.0/zig" ]; then
    ZIG17="${HOME}/.proto/tools/zig/0.17.0/zig"
else
    echo "zig 0.17.0: not found (httpx.zig requires it)" >&2
    exit 127
fi
(cd bench/httpx && "$ZIG17" build -Doptimize=ReleaseFast)
# rebar3 links src, include, and priv into _build. Those directory links make
# moon try to hash a directory. The server only needs the ebin beams.
rm -f bench/mochiweb/_build/default/lib/bolt_bench_mochiweb/src \
    bench/mochiweb/_build/default/lib/bolt_bench_mochiweb/include \
    bench/mochiweb/_build/default/lib/bolt_bench_mochiweb/priv

rows=/tmp/bolt-h1-rows.txt
: >"$rows"

run_target() {
    name=$1
    port=$2
    shift 2
    "$@" >"/tmp/bolt-${name}.log" 2>&1 &
    pid=$!
    trap 'kill "$pid" 2>/dev/null || true' EXIT
    i=0
    while ! curl -sf -o /dev/null --max-time 1 "http://127.0.0.1:${port}/plaintext"; do
        i=$((i + 1))
        if [ "$i" -ge 50 ]; then
            cat "/tmp/bolt-${name}.log" >&2
            exit 1
        fi
        sleep 0.1
    done
    python3 bench/resources.py --name "$name" --pid "$pid" -- ./zig-out/release/bin/bolt-bench --name "$name" --port "$port" \
        --connections "$CONNECTIONS" --warmup "$WARMUP" --duration "$DURATION" | tee -a "$rows"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    trap - EXIT
}

printf "target           workload                  throughput        p50          p99          errors\n"
printf -- "---------------------------------------------------------------------------------------------\n"
run_target "bolt-zig" 18080 ./zig-out/release/bin/bolt --port 18080
run_target "c" 18083 ./bench/c/bolt-bench-c --port 18083
run_target "cpp" 18084 ./bench/cpp/bolt-bench-cpp --port 18084
run_target "rust" 18082 ./bench/rust/target/release/bolt-bench-rust --port 18082
run_target "actix" 18088 ./bench/actix/target/release/bolt-bench-actix --port 18088
run_target "fasthttp" 18087 ./bench/fasthttp/bolt-bench-fasthttp --port 18087
run_target "fastify" 18081 node bench/fastify/server.mjs --port 18081
run_target "mochiweb" 18099 ./bench/mochiweb/server.sh --port 18099
run_target "httpx" 18102 ./bench/httpx/zig-out/bin/bolt-bench-httpx --port 18102

echo
python3 bench/h2table.py "$rows"

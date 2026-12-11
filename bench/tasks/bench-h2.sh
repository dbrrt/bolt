#!/bin/sh
set -eu
set -o pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
cd "$root"
# shellcheck disable=SC1091
. "$root/bench/tasks/args.sh"
load_cargo
sample_args "$@"

echo "cleartext HTTP/2, prior knowledge. Not a ranking claim." >&2
echo "A sample counts when status is 200 and the body is Hello, World!." >&2

c++ -O3 -std=c++20 -Wall -Wextra -Werror -pthread bench/cpp/h2server.cpp -o bench/cpp/bolt-bench-cpp-h2
"$CARGO" build --release --quiet --manifest-path bench/rust/Cargo.toml --target-dir bench/rust/target
"$CARGO" build --release --quiet --manifest-path bench/actix/Cargo.toml --target-dir bench/actix/target
(cd bench/h2go && go build -o bolt-bench-h2-go .)

rows=/tmp/bolt-h2-rows.txt
: >"$rows"

run_target() {
    name=$1
    port=$2
    shift 2
    "$@" >"/tmp/bolt-${name}.log" 2>&1 &
    pid=$!
    trap 'kill "$pid" 2>/dev/null || true' EXIT
    i=0
    while ! curl --http2-prior-knowledge -sf -o /dev/null --max-time 1 "http://127.0.0.1:${port}/plaintext"; do
        i=$((i + 1))
        if [ "$i" -ge 50 ]; then
            echo "h2 ready check failed for ${name} on port ${port}" >&2
            cat "/tmp/bolt-${name}.log" >&2
            exit 1
        fi
        sleep 0.1
    done
    python3 bench/resources.py --name "$name" --pid "$pid" -- ./zig-out/release/bin/bolt-bench --protocol h2 --name "$name" --port "$port" \
        --connections "$CONNECTIONS" --warmup "$WARMUP" --duration "$DURATION" | tee -a "$rows"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    trap - EXIT
}

run_target "bolt-zig" 18080 ./zig-out/release/bin/bolt --port 18080
run_target "node" 18085 node bench/node/h2server.mjs --port 18085
run_target "cpp" 18086 ./bench/cpp/bolt-bench-cpp-h2 --port 18086
run_target "rust" 18082 ./bench/rust/target/release/bolt-bench-rust --port 18082
run_target "actix" 18088 ./bench/actix/target/release/bolt-bench-actix --port 18088
run_target "x-net-http2" 18089 ./bench/h2go/bolt-bench-h2-go --port 18089
run_target "fastify" 18081 node bench/fastify/server.mjs --http2 --port 18081

echo
python3 bench/h2table.py "$rows"

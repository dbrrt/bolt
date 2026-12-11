#!/bin/sh
set -eu
set -o pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
cd "$root"
# shellcheck disable=SC1091
. "$root/bench/tasks/args.sh"
sample_args "$@"

echo "cleartext unary gRPC on HTTP/2, prior knowledge. Not a ranking claim." >&2
echo "Libraries: grpc-go, tonic, @grpc/grpc-js, kotlinx-rpc, grpcio, and grpc-java. One client. Same call." >&2
echo "POST /Greeter/SayHello. A sample counts when grpc-status is 0 and the message is Hello, World!." >&2

load_cargo
if [ -z "${JAVA_HOME:-}" ] && [ -x /opt/homebrew/opt/openjdk/bin/java ]; then
    JAVA_HOME=/opt/homebrew/opt/openjdk
    export JAVA_HOME
    PATH="$JAVA_HOME/bin:$PATH"
    export PATH
fi
( cd bench/grpcgo && go mod tidy && go build -o bolt-bench-grpc-go . )
( cd bench/grpcjs && npm ci --silent )
"$CARGO" build --release --quiet --manifest-path bench/tonic/Cargo.toml --target-dir bench/tonic/target
( cd bench/kxrpc && ./gradlew installDist --quiet )
( cd bench/grpcjava && ../kxrpc/gradlew installDist --quiet )
if ! bench/grpcpy/.venv/bin/python -c "import grpc" >/dev/null 2>&1; then
    py=python3.12
    command -v python3.12 >/dev/null 2>&1 || py="$HOME/.local/bin/python3.12"
    "$py" -m venv bench/grpcpy/.venv
    bench/grpcpy/.venv/bin/pip install -q -r bench/grpcpy/requirements.txt
fi

rows=/tmp/bolt-grpc-rows.txt
empty=/tmp/bolt-grpc-empty
printf '\0\0\0\0\0' >"$empty"
: >"$rows"

run_target() {
    name=$1
    port=$2
    shift 2
    "$@" >"/tmp/bolt-grpc-${name}.log" 2>&1 &
    pid=$!
    trap 'kill "$pid" 2>/dev/null || true' EXIT
    i=0
    while ! curl --http2-prior-knowledge -sf -o /dev/null --max-time 1 \
        -H 'content-type: application/grpc' -H 'te: trailers' \
        --data-binary @"$empty" \
        "http://127.0.0.1:${port}/Greeter/SayHello"; do
        i=$((i + 1))
        if [ "$i" -ge 50 ]; then
            echo "grpc ready check failed for ${name} on port ${port}" >&2
            cat "/tmp/bolt-grpc-${name}.log" >&2
            exit 1
        fi
        sleep 0.1
    done
    python3 bench/resources.py --name "$name" --pid "$pid" -- ./zig-out/release/bin/bolt-bench --protocol grpc --name "$name" --port "$port" \
        --connections "$CONNECTIONS" --warmup "$WARMUP" --duration "$DURATION" | tee -a "$rows"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    trap - EXIT
}

run_target "bolt" 18093 ./zig-out/release/bin/bolt --grpc --port 18093
run_target "grpc-go" 18094 ./bench/grpcgo/bolt-bench-grpc-go --port 18094
run_target "tonic" 18096 ./bench/tonic/target/release/bolt-bench-tonic --port 18096
run_target "grpc-js" 18095 node bench/grpcjs/server.mjs --port 18095
run_target "kotlinx-rpc" 18097 ./bench/kxrpc/build/install/bolt-bench-kxrpc/bin/bolt-bench-kxrpc --port 18097
run_target "grpcio" 18100 bench/grpcpy/.venv/bin/python bench/grpcpy/server.py --port 18100
run_target "grpc-java" 18101 ./bench/grpcjava/build/install/bolt-bench-grpc-java/bin/bolt-bench-grpc-java --port 18101

echo
python3 bench/h2table.py "$rows"

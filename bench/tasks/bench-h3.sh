#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
cd "$root"
# shellcheck disable=SC1091
. "$root/bench/tasks/args.sh"
sample_args "$@"

echo "HTTP/3, one new connection and one GET /plaintext. Not a ranking claim." >&2
echo "bolt uses the in-tree client. quic-go uses the quic-go client. The handshakes are not interchangeable." >&2

(cd bench/h3go && go build -o bolt-bench-h3-go .)

cleanup() {
    [ -n "${bp:-}" ] && kill "$bp" 2>/dev/null || true
    [ -n "${gp:-}" ] && kill "$gp" 2>/dev/null || true
    wait 2>/dev/null || true
}
bp=
gp=
trap cleanup EXIT

./zig-out/release/bin/bolt --http3 --port 18090 >/tmp/bolt-h3.log 2>&1 &
bp=$!
./bench/h3go/bolt-bench-h3-go --mode server --addr 127.0.0.1:18091 \
    --cert src/fixtures/http3_cert.pem --key src/fixtures/http3_key.pem \
    >/tmp/quicgo-h3.log 2>&1 &
gp=$!
sleep 0.3

./zig-out/release/bin/bolt-bench --protocol h3 --name bolt --port 18090 \
    --connections "$CONNECTIONS" --warmup "$WARMUP" --duration "$DURATION"
./bench/h3go/bolt-bench-h3-go --mode load --name quic-go \
    --url https://127.0.0.1:18091/plaintext \
    --connections "$CONNECTIONS" --warmup "$WARMUP" --duration "$DURATION"

#!/bin/sh
set -eu
set -o pipefail
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
cd "$root"
# shellcheck disable=SC1091
. "$root/bench/tasks/args.sh"
load_cargo
sample_args "$@"

echo "HTTP/3, one new connection and one GET /plaintext. Not a ranking claim." >&2
echo "bolt, quic-go, quinn, and aioquic each use their own client. The handshakes are not interchangeable." >&2

(cd bench/h3go && go build -o bolt-bench-h3-go .)
"$CARGO" build --release --quiet --manifest-path bench/h3quinn/Cargo.toml --target-dir bench/h3quinn/target
if ! bench/h3aioquic/.venv/bin/python -c "import aioquic" >/dev/null 2>&1; then
    py=python3.12
    command -v python3.12 >/dev/null 2>&1 || py="$HOME/.local/bin/python3.12"
    "$py" -m venv bench/h3aioquic/.venv
    bench/h3aioquic/.venv/bin/pip install -q -r bench/h3aioquic/requirements.txt
fi

cleanup() {
    [ -n "${bp:-}" ] && kill "$bp" 2>/dev/null || true
    [ -n "${gp:-}" ] && kill "$gp" 2>/dev/null || true
    [ -n "${qp:-}" ] && kill "$qp" 2>/dev/null || true
    [ -n "${ap:-}" ] && kill "$ap" 2>/dev/null || true
    wait 2>/dev/null || true
}
bp=
gp=
qp=
ap=
trap cleanup EXIT

./zig-out/release/bin/bolt --http3 --port 18090 >/tmp/bolt-h3.log 2>&1 &
bp=$!
./bench/h3go/bolt-bench-h3-go --mode server --addr 127.0.0.1:18091 \
    --cert src/fixtures/http3_cert.pem --key src/fixtures/http3_key.pem \
    >/tmp/quicgo-h3.log 2>&1 &
gp=$!
./bench/h3quinn/target/release/bolt-bench-h3-quinn --mode server --addr 127.0.0.1:18092 \
    --cert src/fixtures/http3_cert.pem --key src/fixtures/http3_key.pem \
    >/tmp/quinn-h3.log 2>&1 &
qp=$!
./bench/h3aioquic/.venv/bin/python bench/h3aioquic/main.py --mode server --addr 127.0.0.1:18098 \
    --cert src/fixtures/http3_cert.pem --key src/fixtures/http3_key.pem \
    >/tmp/aioquic-h3.log 2>&1 &
ap=$!
sleep 0.3

rows=/tmp/bolt-h3-rows.txt
: >"$rows"

python3 bench/resources.py --name bolt --pid "$bp" -- ./zig-out/release/bin/bolt-bench --protocol h3 --name bolt --port 18090 \
    --connections "$CONNECTIONS" --warmup "$WARMUP" --duration "$DURATION" | tee -a "$rows"
python3 bench/resources.py --name quic-go --pid "$gp" -- ./bench/h3go/bolt-bench-h3-go --mode load --name quic-go \
    --url https://127.0.0.1:18091/plaintext \
    --connections "$CONNECTIONS" --warmup "$WARMUP" --duration "$DURATION" | tee -a "$rows"
python3 bench/resources.py --name quinn --pid "$qp" -- ./bench/h3quinn/target/release/bolt-bench-h3-quinn --mode load --name quinn \
    --url https://127.0.0.1:18092/plaintext \
    --connections "$CONNECTIONS" --warmup "$WARMUP" --duration "$DURATION" | tee -a "$rows"
python3 bench/resources.py --name aioquic --pid "$ap" -- ./bench/h3aioquic/.venv/bin/python bench/h3aioquic/main.py --mode load --name aioquic \
    --url https://127.0.0.1:18098/plaintext \
    --connections "$CONNECTIONS" --warmup "$WARMUP" --duration "$DURATION" | tee -a "$rows"

echo
python3 bench/h2table.py "$rows"

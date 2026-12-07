#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
cd "$root"
# shellcheck disable=SC1091
. "$root/bench/tasks/args.sh"
load_cargo
listen_args 8082 "$@"

"$CARGO" build --release --manifest-path bench/rust/Cargo.toml --target-dir bench/rust/target
exec ./bench/rust/target/release/bolt-bench-rust --address "$ADDR" --port "$PORT"

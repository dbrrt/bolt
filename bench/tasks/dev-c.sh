#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
cd "$root"
# shellcheck disable=SC1091
. "$root/bench/tasks/args.sh"
listen_args 8083 "$@"

cc -O3 -std=c11 -Wall -Wextra -Werror -pthread bench/c/server.c -o bench/c/bolt-bench-c
exec ./bench/c/bolt-bench-c --address "$ADDR" --port "$PORT"

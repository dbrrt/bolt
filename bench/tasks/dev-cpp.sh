#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
cd "$root"
# shellcheck disable=SC1091
. "$root/bench/tasks/args.sh"
listen_args 8084 "$@"

c++ -O3 -std=c++20 -Wall -Wextra -Werror -pthread bench/cpp/server.cpp -o bench/cpp/bolt-bench-cpp
exec ./bench/cpp/bolt-bench-cpp --address "$ADDR" --port "$PORT"

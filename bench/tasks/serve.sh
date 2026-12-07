#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
cd "$root"
# shellcheck disable=SC1091
. "$root/bench/tasks/args.sh"

kind=${1:?server kind}
shift
case $kind in
    bolt) listen_args 8080 "$@" ;;
    fastify) listen_args 8081 "$@" ;;
    *)
        echo "unknown server: $kind" >&2
        exit 1
        ;;
esac

case $kind in
    bolt)
        exec ./zig-out/release/bin/bolt --address "$ADDR" --port "$PORT"
        ;;
    fastify)
        exec node bench/fastify/server.mjs --address "$ADDR" --port "$PORT"
        ;;
esac

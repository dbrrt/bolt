#!/bin/sh
set -eu
port=18099
while [ $# -gt 0 ]; do
    case $1 in
        --port)
            port=${2:?missing --port value}
            shift 2
            ;;
        *)
            echo "unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
case $port in
    "" | *[!0-9]*)
        echo "port must be a non-negative integer, got: $port" >&2
        exit 2
        ;;
esac
root=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
if command -v erl >/dev/null 2>&1; then
    ERL=$(command -v erl)
elif [ -x /opt/homebrew/bin/erl ]; then
    ERL=/opt/homebrew/bin/erl
else
    echo "erl: not found" >&2
    exit 127
fi
exec "$ERL" -noshell -noinput \
    -pa "$root/_build/default/lib/mochiweb/ebin" \
    -pa "$root/_build/default/lib/bolt_bench_mochiweb/ebin" \
    -run bolt_bench_mochiweb main "$port"

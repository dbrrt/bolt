# Shared argument checks for moon task scripts. Sourced, not executed.

require_uint() {
    name=$1
    value=$2
    case $value in
        "" | *[!0-9]*)
            printf '%s must be a non-negative integer, got: %s\n' "$name" "$value" >&2
            exit 1
            ;;
    esac
}

# Positional connections, warmup, duration. Missing words keep 64, 1, 3.
sample_args() {
    if [ "$#" -ge 1 ]; then
        require_uint connections "$1"
        CONNECTIONS=$1
    else
        CONNECTIONS=64
    fi
    if [ "$#" -ge 2 ]; then
        require_uint warmup "$2"
        WARMUP=$2
    else
        WARMUP=1
    fi
    if [ "$#" -ge 3 ]; then
        require_uint duration "$3"
        DURATION=$3
    else
        DURATION=3
    fi
    if [ "$#" -gt 3 ]; then
        echo "too many arguments" >&2
        exit 1
    fi
}

# Address then port. Missing words keep the defaults the caller passes.
listen_args() {
    default_port=$1
    shift
    ADDR=${1:-127.0.0.1}
    if [ "$#" -ge 2 ]; then
        require_uint port "$2"
        PORT=$2
    else
        PORT=$default_port
    fi
    if [ "$#" -gt 2 ]; then
        echo "too many arguments" >&2
        exit 1
    fi
}

# justfile resolved cargo the same way: PATH, else the proto/puccinialin cache.
load_cargo() {
    if [ -z "${CARGO_HOME:-}" ]; then
        CARGO_HOME="${HOME}/Library/Caches/puccinialin/cargo"
        export CARGO_HOME
    fi
    if [ -z "${RUSTUP_HOME:-}" ]; then
        RUSTUP_HOME="${HOME}/Library/Caches/puccinialin/rustup"
        export RUSTUP_HOME
    fi
    if command -v cargo >/dev/null 2>&1; then
        CARGO=$(command -v cargo)
    else
        CARGO="${CARGO_HOME}/bin/cargo"
    fi
    if [ ! -x "$CARGO" ]; then
        echo "cargo: not found" >&2
        exit 127
    fi
}

export CARGO_HOME := env("CARGO_HOME", home_directory() / "Library/Caches/puccinialin/cargo")
export RUSTUP_HOME := env("RUSTUP_HOME", home_directory() / "Library/Caches/puccinialin/rustup")
cargo := if `command -v cargo || true` != "" { "cargo" } else { CARGO_HOME / "bin/cargo" }

# Start the ReleaseFast Zig baseline server. Defaults to 127.0.0.1:8080.
dev address="127.0.0.1" port="8080":
    zig build run -Doptimize=ReleaseFast -- --address {{address}} --port {{port}}

# Start the Fastify comparison server. Defaults to 127.0.0.1:8081.
dev-fastify address="127.0.0.1" port="8081":
    node bench/fastify/server.mjs --address {{address}} --port {{port}}

# Start the Rust (axum + tokio) comparison server. Defaults to 127.0.0.1:8082.
dev-rust address="127.0.0.1" port="8082":
    {{cargo}} run --release --manifest-path bench/rust/Cargo.toml -- --address {{address}} --port {{port}}

# Start the C comparison server. Defaults to 127.0.0.1:8083.
dev-c address="127.0.0.1" port="8083":
    cc -O3 -std=c11 -Wall -Wextra -Werror -pthread bench/c/server.c -o bench/c/bolt-bench-c
    ./bench/c/bolt-bench-c --address {{address}} --port {{port}}

# Start the C++ comparison server. Defaults to 127.0.0.1:8084.
dev-cpp address="127.0.0.1" port="8084":
    c++ -O3 -std=c++20 -Wall -Wextra -Werror -pthread bench/cpp/server.cpp -o bench/cpp/bolt-bench-cpp
    ./bench/cpp/bolt-bench-cpp --address {{address}} --port {{port}}

# Benchmark the Zig baseline, C, C++, Rust, and Fastify on all four workloads.
bench connections="64" warmup="1" duration="3":
    #!/usr/bin/env sh
    set -eu
    zig build -Doptimize=ReleaseFast
    cc -O3 -std=c11 -Wall -Wextra -Werror -pthread bench/c/server.c -o bench/c/bolt-bench-c
    c++ -O3 -std=c++20 -Wall -Wextra -Werror -pthread bench/cpp/server.cpp -o bench/cpp/bolt-bench-cpp
    {{cargo}} build --release --quiet --manifest-path bench/rust/Cargo.toml --target-dir bench/rust/target

    run_target() {
        name="$1"
        port="$2"
        shift 2
        "$@" >"/tmp/bolt-${name}.log" 2>&1 &
        pid=$!
        trap 'kill "$pid" 2>/dev/null || true' EXIT
        i=0
        while ! curl -sf -o /dev/null --max-time 1 "http://127.0.0.1:${port}/plaintext"; do
            i=$((i + 1))
            if [ "$i" -ge 50 ]; then
                cat "/tmp/bolt-${name}.log" >&2
                exit 1
            fi
            sleep 0.1
        done
        ./zig-out/bin/bolt-bench --name "$name" --port "$port" \
            --connections {{connections}} --warmup {{warmup}} --duration {{duration}}
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        trap - EXIT
    }

    printf "target           workload                  throughput        p50          p99          errors\n"
    printf -- "---------------------------------------------------------------------------------------------\n"
    run_target "bolt-zig" 18080 ./zig-out/bin/bolt --port 18080
    run_target "c"        18083 ./bench/c/bolt-bench-c --port 18083
    run_target "cpp"      18084 ./bench/cpp/bolt-bench-cpp --port 18084
    run_target "rust"     18082 ./bench/rust/target/release/bolt-bench-rust --port 18082
    run_target "fastify"  18081 node bench/fastify/server.mjs --port 18081

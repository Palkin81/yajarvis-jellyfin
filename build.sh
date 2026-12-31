#!/bin/sh
set -eu
cd "$(dirname "$0")"

# Native build verifies the developer/CI host architecture.
cargo build --release --target x86_64-unknown-linux-gnu -p plugin

# Station binary: aarch64 Linux musl, cross-compiled through Zig.
rustup target add aarch64-unknown-linux-musl
command -v zig >/dev/null 2>&1 || {
    echo "Для aarch64 требуется установленный zig." >&2
    exit 1
}
cargo install cargo-zigbuild --locked
cargo zigbuild --release --target aarch64-unknown-linux-musl -p plugin

mkdir -p dist/arm64
cp target/aarch64-unknown-linux-musl/release/plugin dist/arm64/plugin
jq '.arch = "arm64"' plugin.json > dist/arm64/plugin.json
(cd dist/arm64 && zip -q -j ../jarvis-plugin-arm64.zip plugin plugin.json)
echo "Built dist/jarvis-plugin-arm64.zip"

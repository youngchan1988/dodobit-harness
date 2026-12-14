#!/usr/bin/env bash
# Builds libwasm_run_dart for this machine from the wasm_run package's Rust
# sources (GitHub release downloads are blocked here). The result is picked up
# by the `hooks: user_defines:` entry in pubspec.yaml.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
pkg="$(ls -d "$HOME"/.pub-cache/hosted/pub.dev/wasm_run-* | sort | tail -1)"
if [ -z "$pkg" ]; then
  echo "wasm_run package not in the pub cache; run 'dart pub get' first" >&2
  exit 1
fi
rm -rf "$here/native-build"
mkdir -p "$here/native-build/.cargo"
cp -R "$pkg/native/." "$here/native-build/"
cat > "$here/native-build/.cargo/config.toml" <<'EOF'
# crates.io is unreachable from this machine; use the rsproxy mirror.
[source.crates-io]
replace-with = "rsproxy-sparse"
[source.rsproxy-sparse]
registry = "sparse+https://rsproxy.cn/index/"
[net]
git-fetch-with-cli = true
EOF
(cd "$here/native-build" && cargo build --release)
echo "built $here/native-build/target/release/libwasm_run_dart.dylib"

#!/usr/bin/env bash
# Install the Rust toolchain that builds rattlerthis on this runner and make
# it the default. rustup ships with every runner image used here.
#
# + Windows x64 builds for x86_64-pc-windows-gnu. The Rust host is that one
#   too, or, with `msvc`, x86_64-pc-windows-msvc, the default of rustup.
# + Windows ARM64 keeps the MSVC host for build scripts and adds the
#   aarch64-pc-windows-gnullvm target (see win-arm64.yaml).
#
# usage: setup-rust.sh <version> [msvc]
#   <version>: stable, or a version such as 1.91.1
set -euo pipefail

version="${1:?usage: setup-rust.sh <version> [msvc]}"
host="${2:-}"

toolchain="${version}"
target=""
case "${RUNNER_OS}-${RUNNER_ARCH}-${host}" in
  Windows-X64-msvc)
    toolchain="${version}-x86_64-pc-windows-msvc"
    target="x86_64-pc-windows-gnu"
    ;;
  Windows-X64-) toolchain="${version}-x86_64-pc-windows-gnu" ;;
  Windows-ARM64-) target="aarch64-pc-windows-gnullvm" ;;
  *-) ;;
  *)
    echo "Unknown Rust host '${host}' for ${RUNNER_OS} ${RUNNER_ARCH}." >&2
    exit 1
    ;;
esac

rustup toolchain install "${toolchain}" --profile minimal --no-self-update
rustup default "${toolchain}"
if [ -n "${target}" ]; then
  rustup target add "${target}"
fi
rustc -vV
cargo --version

#!/usr/bin/env bash
# Install the Rust toolchain that builds rattlerthis on this runner and make
# it the default. rustup ships with every runner image used here.
#
# + Windows x64 uses the x86_64-pc-windows-gnu host, so that the C code of
#   `zstd-sys` is built with Rtools's gcc (see R-CMD-check.yaml).
# + Windows ARM64 keeps the MSVC host for build scripts and adds the
#   aarch64-pc-windows-gnullvm target (see win-arm64.yaml).
#
# usage: setup-rust.sh <version>   (stable, or a version such as 1.91.1)
set -euo pipefail

version="${1:?usage: setup-rust.sh <version>}"

toolchain="${version}"
target=""
case "${RUNNER_OS}-${RUNNER_ARCH}" in
  Windows-X64) toolchain="${version}-x86_64-pc-windows-gnu" ;;
  Windows-ARM64) target="aarch64-pc-windows-gnullvm" ;;
esac

rustup toolchain install "${toolchain}" --profile minimal --no-self-update
rustup default "${toolchain}"
if [ -n "${target}" ]; then
  rustup target add "${target}"
fi
rustc -vV
cargo --version

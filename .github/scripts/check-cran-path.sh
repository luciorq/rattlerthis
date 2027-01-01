#!/usr/bin/env bash
# Build the source package with src/rust/vendor.tar.xz in it and run
# `R CMD check --as-cran` on it the way CRAN does: NOT_CRAN unset, so
# tools/config.R builds with `-j 2 --offline` from the vendored crates. Fails
# if the check has an error, or if the install did not use the tarball. The
# tests run afterwards, against the installed package (run-tests.R).
#
# usage (from the package root): check-cran-path.sh <check dir>
set -euo pipefail

check_dir="${1:?usage: check-cran-path.sh <check dir>}"

# tools/config.R takes any non-empty value as "not CRAN", and `setup-r` may
# export NOT_CRAN=true.
unset NOT_CRAN DEBUG
export _R_CHECK_CRAN_INCOMING_=false

if [ ! -f src/rust/vendor.tar.xz ]; then
  echo "src/rust/vendor.tar.xz is missing." >&2
  exit 1
fi

rm -f rattlerthis_*.tar.gz
R CMD build --no-manual .
pkg="$(ls rattlerthis_*.tar.gz)"
tar -tzf "${pkg}" > pkg-files.txt
if ! grep -q '^rattlerthis/src/rust/vendor\.tar\.xz$' pkg-files.txt; then
  echo "${pkg} does not hold src/rust/vendor.tar.xz." >&2
  exit 1
fi

mkdir -p "${check_dir}"
status=0
R CMD check --as-cran --no-manual --no-tests -o "${check_dir}" "${pkg}" || status=$?

log="${check_dir}/rattlerthis.Rcheck/00install.out"
if [ "${status}" -ne 0 ]; then
  echo "== last lines of ${log}"
  tail -n 60 "${log}" || true
  exit "${status}"
fi
# Searched as a file, not through a pipe: `grep -q` stops at the first match,
# and with `pipefail` the broken pipe of the command before it would count as
# "not found".
tr -d '\r' < "${log}" > install-log.txt
# The recipe echoes its own text, so match whole output lines.
grep -E '^Using (cargo|rustc) ' install-log.txt
# Windows x64 only: which linker tools/config.R chose (`@LINK_FLAGS@`).
grep -E '^(GNU ld|The version of GNU ld) ' install-log.txt || true
for line in 'Building for CRAN\.' '=== Using offline vendor tarball ==='; do
  if ! grep -qE "^${line}\$" install-log.txt; then
    echo "The install log has no line '${line}': not the CRAN build." >&2
    exit 1
  fi
done
if ! grep -q 'cargo build -j 2 --offline' install-log.txt; then
  echo "cargo did not run with '-j 2 --offline'." >&2
  exit 1
fi
echo "Built offline from src/rust/vendor.tar.xz."

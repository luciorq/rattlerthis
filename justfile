#!/usr/bin/env just
# shellcheck shell=bash

package_name := 'rattlerthis'

github_org := 'luciorq'

# On Linux, rattlerthis links the system OpenSSL found through `pkg-config`
# (`openssl-sys`). With R from a conda/pixi environment (e.g. pixi global
# `r-base`) that OpenSSL lives in R's environment, and R's activation finds
# it. But a `cargo` from another conda/pixi environment (e.g. pixi global
# `rust`) activates that one, and the conda `pkg-config` wrapper then
# searches `$CONDA_PREFIX`, the Rust environment, and fails with "Could not
# find directory of OpenSSL installation". `PKG_CONFIG_PATH` is searched
# first, so every recipe gets the directory of the `openssl.pc` that R's
# own `pkg-config` sees, in front of any existing value. With a system
# OpenSSL this is the system directory, which changes nothing. Not needed on
# macOS and Windows (native TLS).
#
# A plain `cargo` (as in `update-vendor`'s offline check) does not run with
# R's `PATH` either, so `openssl-sys` may not find `pkg-config` at all.
# `PKG_CONFIG` names the binary R itself finds; the `pkg-config` crate that
# `openssl-sys` uses reads it.
export PKG_CONFIG := if os() == "linux" { `Rscript -e 'p <- Sys.which("pkg-config"); cat(if (nzchar(p)) p else "pkg-config")'` } else { env_var_or_default("PKG_CONFIG", "pkg-config") }
export PKG_CONFIG_PATH := if os() == "linux" { `Rscript -e 'd <- tryCatch(suppressWarnings(system2("pkg-config", c("--variable=pcfiledir", "openssl"), stdout = TRUE, stderr = FALSE)), error = function(e) character()); d <- c(utils::head(d, 1L), Sys.getenv("PKG_CONFIG_PATH")); cat(paste(d[!is.na(d) & nzchar(d)], collapse = ":"))'` } else { env_var_or_default("PKG_CONFIG_PATH", "") }

@default:
  just --choose

# >>> rstats-package-dev-tasks >>>

# =============================================================================
# General R Package Development Tasks
# =============================================================================

# Update Package Documentation
document:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  R -q -s -e 'devtools::load_all(quiet=TRUE);usethis::use_tidy_description();';
  R -q -s -e 'devtools::load_all(quiet=TRUE);devtools::document(quiet=TRUE);';
  \builtin echo "Documentation updated!";

# Lint R Package Code and Documentation
lint:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  R -q -s -e 'devtools::load_all(quiet=TRUE);withr::with_options(list(styler.quiet=TRUE),code={styler::style_pkg(exclude_dirs=c("packrat","renv","revdep"))});';
  air format ./R/ || true;
  air format ./tests/ || true;
  (jarl check . --select ALL || jarl check . --select ALL --statistics) || true;
  # TODO: @luciorq: This is not capturing lines where `@return` has a line break just after it it.
  find ./R/ -type f -name "*.R" -exec sed -i -e "s|^#' \@return |#' \@returns |g" {} +
  find ./R/ -type f -name "*.R" -exec sed -i -e "s|^#' \@return$|#' \@returns|g" {} +
  just document;
  # Remove duplicate lines from .gitignore and .Rbuildignore without changing their order
  awk '!seen[$0]++' .gitignore > .gitignore.tmp && \mv .gitignore.tmp .gitignore;
  awk '!seen[$0]++' .Rbuildignore > .Rbuildignore.tmp && \mv .Rbuildignore.tmp .Rbuildignore;
  \builtin echo "Linting done!";

# Run All Unit Tests
test: lint
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  R -q -s -e 'withr::with_envvar(new=list(`TESTTHAT_CPUS`=4),code={devtools::load_all(quiet=TRUE);devtools::run_examples();});';
  R -q -s -e 'withr::with_envvar(new=list(`TESTTHAT_CPUS`=4),code={withr::with_options(list(crayon.enabled=FALSE,cli.unicode=FALSE),code={devtools::load_all(quiet=TRUE);devtools::test(pkg=".");})});';
  \builtin echo "All tests passed!";

# Build and Lint README File
build-readme: lint
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  # Lint markdown files
  [[ -f ./README.Rmd ]] && cat ./README.Rmd | rumdl check --stdin --disable 'MD046' || true;
  [[ -f ./README.qmd ]] && cat ./README.qmd | rumdl check --stdin --disable 'MD046' || true;
  just install-deps;
  R -q -s -e 'pak::local_install(upgrade=TRUE, dependencies=TRUE);';
  # R -q -s -e 'devtools::install(pkg = ".", build_vignettes = TRUE, dependencies = c("Imports", "Suggests", "Depends"), upgrade = "always");';
  [[ -f ./README.Rmd ]] && R -q -s -e 'devtools::load_all(quiet=TRUE);if(file.exists("README.Rmd")){rmarkdown::render("README.Rmd", encoding="UTF-8")};' || true;
  [[ -f ./README.qmd ]] && quarto render README.qmd --to gfm || true;
  # Lint Final README.md
  sed -i -e 's|[[:blank:]]*$||g' README.md;
  sed -i -e '/./,$!d' README.md;
  sed -i '/<!-- badges: start -->/{n; /^\s*$/d}' README.md;
  rumdl check README.md || true;
  markdownlint README.md || true;
  markdownlint-cli2 --no-globs README.md || true;
  \builtin echo "README built and linted!";

# Run All Examples in the Documentation Including `dontrun`
test-all-examples: document
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  R -q -s -e 'devtools::load_all(quiet=TRUE);devtools::document(quiet=TRUE);devtools::run_examples(run_dontrun = TRUE, run_donttest = TRUE);';

# Run Tests from a Specific Test File
test-file file_name:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  R -q -s -e 'devtools::load_all(quiet=TRUE);devtools::test_active_file("tests/testthat/test-{{ file_name }}.R")';

# Run R CMD Check on the Package With Cran Like Checks
check: test test-all-examples build-readme
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  R -q -s -e 'rcmdcheck::rcmdcheck(args = c("--as-cran"), repos = c(CRAN = "https://cloud.r-project.org"));';

# Force GitHub Actions Checks to start for the main branch
check-gha-trigger:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  gh workflow run "r-cmd-check" --ref main;

# Print latest GitHub Actions Checks results for the main branch
monitor-gha:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  gh run list;
  latest_job_id="$(gh run list -w "r-cmd-check" --json databaseId --jq '.[0].databaseId')";
  gh run view "${latest_job_id}";

# Tag the Latest Commit with Version from the DESCRIPTION File
git-tag:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  git pull origin --tags || true;
  git pull upstream --tags || true;
  __r_pkg_version="$(R -q --no-echo --silent -e 'suppressMessages({pkgload::load_all(quiet=TRUE)});cat(as.character(utils::packageVersion("{{ package_name }}")));')";
  \builtin echo -ne "Tagging version: ${__r_pkg_version}\n";
  git tag -a "v${__r_pkg_version}" HEAD -m "Version ${__r_pkg_version} released";
  # git push --tags;
  # git pull upstream --tags;
  # git push upstream --tags;

# Build Vignettes
build-vignettes:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  R -q -s -e 'devtools::load_all(quiet=TRUE);devtools::document(quiet=TRUE);';
  just install-deps;
  just install-local;
  # TODO: `devtools::install()` changed completely its signature by using
  # + `pak::local_install_deps()` for managing dependencies.
  # R -q -s -e 'devtools::install(pkg = ".", build_vignettes = TRUE, dependencies = c("Imports", "Suggests", "Depends"), upgrade = "always");';
  R -q -s -e 'devtools::install(pkg = ".", build_vignettes = TRUE, dependencies = TRUE, upgrade = TRUE);';
  R -q -s -e 'print(vignette(package = "{{ package_name }}"));';

# Install Package Development Dependencies Including Suggests
install-deps:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  R -q -s -e 'if(!requireNamespace("pak", quietly=TRUE)) {install.packages("pak")};';
  R -q -s -e 'pak::local_install_dev_deps(upgrade=TRUE, dependencies=TRUE);';

# Install Local Version of the Package With All Dependencies
install-local:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  R -q -s -e 'if(!requireNamespace("pak", quietly=TRUE)) {install.packages("pak")};';
  R -q -s -e 'pak::local_install(upgrade=TRUE, dependencies=TRUE);';

# Install Dev Environment Dependencies
install-dev-deps: install-deps
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  R -q -s -e 'pak::local_install_dev_deps(dependencies="Config/Needs/dev", upgrade=TRUE)';

# Build the pkgdown Website
build-pkgdown-website: install-deps
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  R -q -s -e 'pak::pak("pkgdown", upgrade=TRUE, dependencies=TRUE);';
  R -q -s -e 'pkgdown::build_favicons(overwrite=FALSE);';
  R -q -s -e 'devtools::document(quiet=TRUE);devtools::load_all(quiet=TRUE);pkgdown::build_site();';
  # Steps for manually deploying the pkgdown website,
  # + not necessary if using GitHub Actions.
  # git add docs/;
  # git add pkgdown/;
  # git add _pkgdown.yml;
  # git commit -m "chore: update pkgdown website";
  # git push;

# Release a New Version on GitHub Releases Using Content From NEWS.md
release-github:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  # Using `gh` cli to create a new release.
  # e.g.: `gh release create v0.1.0 --title "v0.1.0" --notes "First Zenodo archiving release"`.
  # Using `usethis` to create a new release.
  # First, change the NEWS.md header temporarily to make usethis happy
  # + Check: <https://github.com/r-lib/pkgdown/issues/2897>
  # + <https://github.com/r-lib/usethis/issues/2130>
  # + <https://github.com/tidyverse/style/issues/245#issuecomment-2959459898>
  sed -i -e "s|^## {{ package_name }}|# {{ package_name }}|g" NEWS.md;
  R -q -e 'devtools::load_all(quiet=TRUE);usethis::use_github_release();';
  sed -i -e "s|^# {{ package_name }}|## {{ package_name }}|g" NEWS.md;
  \builtin echo "Check the GH Releases!";

# Steps to Run Before Releasing a New Version
pre-release:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  # TODO: Update version on NEWS.md and DESCRIPTION files.
  # TODO: If using changelog links, also perform a git push and tag,
  # + so `url_check()` do not fail.
  # git commit -m "chore: prepare for vX.Y.Z release";
  # git push;
  # just git-tag;
  # git push --tags;
  # git push upstream --tags;
  R -q -s -e 'urlchecker::url_check()';
  # R -q -s -e 'devtools::build_readme()';
  just build-readme;
  R -q -s -e 'withr::with_options(list(repos = c(CRAN = "https://cloud.r-project.org")), {devtools::check(remote = TRUE, manual = TRUE)})';
  R -q -s -e 'devtools::check_win_devel()';
  # R -q -s -e 'if(!requireNamespace("revdepcheck", quietly=TRUE)) pak::pak("r-lib/revdepcheck");';
  # R -q -s -e 'revdepcheck::revdep_reset();';
  # R -q -s -e 'revdepcheck::revdep_check(num_workers = 4);';
  # TODO: Update CRAN comments with output from `check`.
  # cat ./cran-comments.md;
  # usethis::use_version('patch')
  # devtools::build_rmd("vignettes/my-vignette.Rmd")
  # just build-vignettes;
  \builtin echo "Pre-release checks done!";
  # TODO: This step needs to be run manually, from R.
  # + Wait for previous `check_win_devel()` to finish.
  # devtools::submit_cran();
  # TODO: Check your email! Click the link, and check all boxes!
  # TODO: When accepted run:
  # just release-github;
  # TODO: Update Zenodo archive with the new release.
  # + Update the DOI badge in the README file.
  \builtin echo "Release successful!";

# Link current branch devdocs to project root
link-dev-docs branch_name:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  # Example usage: `just link-dev-docs feat-new-feature`
  dev_docs_dir='.github/devdocs/{{ branch_name }}';
  if [[ ! -d "${dev_docs_dir}" ]]; then
    \mkdir -p "${dev_docs_dir}";
  fi;
  for file_name in PLAN.md TODO.md; do
    # Check if the file exists in the devdocs directory
    if [[ ! -f ${dev_docs_dir}/${file_name} ]]; then
      \builtin echo -ne "${file_name} does not exist in the devdocs directory for branch: {{ branch_name }}\n";
      \builtin continue;
    fi
    if [[ ! -f "${file_name}" && ! -L "${file_name}" ]]; then
      \builtin echo -ne "${file_name} does not exist in the project root. Creating symlink from ${dev_docs_dir}/${file_name} to project root\n";
      \ln -s "${dev_docs_dir}/${file_name}" ./"${file_name}";
      \builtin continue;
    fi
    # Check if file_name is a symlink but pointing to a different file
    if [[ -L "${file_name}" && "$(readlink "${file_name}")" != "${dev_docs_dir}/${file_name}" ]]; then
      \builtin echo -ne "${file_name} is a symlink but pointing to a different file. Check it's content.\n";
      \builtin continue;
    fi
    diff_res="$(diff "${file_name}" "${dev_docs_dir}/${file_name}")";
    diff_exit_code=${?:-1};
    if [[ ${diff_exit_code} -ne 0 && -n "${diff_res}" && -f "${dev_docs_dir}/${file_name}" ]]; then
      \builtin echo -ne "Differences found in ${file_name} for branch: {{ branch_name }}. Check before continuing.\n";
      \builtin echo -ne "${diff_res}\n";
      \builtin continue;
    fi
    # Check if none of them are symlinks and there is no difference, then create symlinks from devdocs to project root
    if [[ ${diff_exit_code} -eq 0 && -f "${dev_docs_dir}/${file_name}" && ! -L "${file_name}" ]]; then
      \builtin echo -ne "No differences found in ${file_name} for branch: {{ branch_name }}\n";
      \builtin echo -ne "Creating symlink from ${dev_docs_dir}/${file_name} to project root\n";
      \rm -f ./"${file_name}";
      \ln -s "${dev_docs_dir}/${file_name}" ./"${file_name}";
    fi
  done

# <<< rstats-package-dev-tasks <<<

# =============================================================================
# Rattlerthis specific Tasks
# =============================================================================

# Compile and install the package (release build, as users get it) into the
# default library (with pixi global R, the `r-base` environment), or into
# `lib` when given. condathis is installed first, into the same library:
# rattlerthis registers itself as a condathis backend in `.onLoad()`, and an
# older condathis fails that load ("does not implement the full backend
# contract"). condathis comes from the source tree `condathis_src`, relative
# to this directory (default: the sibling checkout, with its uncommitted
# changes), or from GitHub when
# that directory does not exist. Both packages are built from source
# tarballs in a temporary directory, never in place: an in-place
# `R CMD INSTALL` runs `cleanup`, and a release build deletes
# `src/rust/target`. The OpenSSL lookup comes from `PKG_CONFIG_PATH` above.
#
# Compile and Install the Package and the Latest condathis
install-build lib='' condathis_src='../condathis':
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  work_dir="$(\mktemp -d)";
  trap '\rm -rf "${work_dir}"' EXIT;
  \builtin echo "PKG_CONFIG_PATH=${PKG_CONFIG_PATH:-}";
  lib_args=();
  if [[ -n '{{ lib }}' ]]; then
    \mkdir -p '{{ lib }}';
    lib_args=(-l '{{ lib }}');
  fi;
  if [[ -f '{{ condathis_src }}/DESCRIPTION' ]]; then
    \builtin echo "=== Installing condathis from {{ condathis_src }} ===";
    condathis_dir="$(\realpath '{{ condathis_src }}')";
    (\builtin cd "${work_dir}" && R CMD build --no-build-vignettes --no-manual --no-resave-data "${condathis_dir}" >/dev/null);
    R CMD INSTALL "${lib_args[@]}" "${work_dir}"/condathis_*.tar.gz;
  else
    \builtin echo "=== {{ condathis_src }} not found: installing condathis from GitHub ===";
    R -q -s -e 'if (!requireNamespace("pak", quietly = TRUE)) install.packages("pak"); pak::pak("luciorq/condathis", lib = if (nzchar("{{ lib }}")) "{{ lib }}" else .libPaths()[[1L]], upgrade = FALSE, ask = FALSE)';
  fi;
  \builtin echo "=== Installing {{ package_name }} ===";
  (\builtin cd "${work_dir}" && R CMD build --no-build-vignettes --no-manual --no-resave-data '{{ justfile_directory() }}' >/dev/null);
  R CMD INSTALL "${lib_args[@]}" "${work_dir}"/{{ package_name }}_*.tar.gz;
  R -q -s -e 'lib <- if (nzchar("{{ lib }}")) "{{ lib }}" else NULL; for (p in c("condathis", "{{ package_name }}")) cat(p, as.character(utils::packageVersion(p, lib.loc = lib)), "installed\n")';

# Report the dependency graph's true MSRV and check it against both the value
# declared in `src/rust/Cargo.toml`/`DESCRIPTION` and CRAN's own floor.
#
# CRAN's lowest Rust across active build flavours is the real budget here
# (1.91.1 on macOS arm64 oldrel as of 2026-08-12; other machines run
# 1.92-1.94 -- see <https://extendr.rs/publishing/cran-msrv/>). Dependency
# bumps silently raise the graph's requirement, so this is worth re-running
# after every `just update-vendor`: the failure mode is not a build error
# here, it's a rejected CRAN submission on the one machine that lags.
check-msrv cran_floor='1.91.1':
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  cargo metadata --format-version 1 --manifest-path src/rust/Cargo.toml \
    | CRAN_FLOOR='{{ cran_floor }}' python3 -c '
  import json, os, sys
  m = json.load(sys.stdin)
  def norm(v):
      p = [int(x) for x in v.split(".")]
      return tuple(p + [0] * (3 - len(p)))
  rv = [(p["rust_version"], p["name"], p["version"]) for p in m["packages"] if p.get("rust_version")]
  rv.sort(key=lambda r: norm(r[0]), reverse=True)
  graph = rv[0][0]
  declared = next(p["rust_version"] for p in m["packages"] if p["name"] == "rattlerthis")
  floor = os.environ["CRAN_FLOOR"]
  print("Crates driving the MSRV:")
  for r in rv[:6]:
      print(f"  rust {r[0]:8}  {r[1]} {r[2]}")
  print()
  print(f"  graph requires : {graph}")
  print(f"  declared       : {declared}")
  print(f"  CRAN floor     : {floor}")
  print()
  bad = False
  if norm(declared) < norm(graph):
      print(f"FAIL: declared {declared} is BELOW what the graph needs ({graph}).")
      print("      Users between the two get a doomed build instead of a clean error.")
      bad = True
  if norm(graph) > norm(floor):
      print(f"FAIL: graph needs {graph}, above CRAN floor {floor}.")
      print("      The lagging CRAN machine cannot build this. Pin deps back.")
      bad = True
  if not bad:
      print(f"OK: {graph} <= {floor}, declared as {declared}.")
  sys.exit(1 if bad else 0)
  '

# Pinned vendoring tools (tools/vendor/pixi.toml). `--locked` fails if
# pixi.lock does not match pixi.toml; `--clean-env` passes no caller
# variables but HOME, USER, SHELL and the locale (and PATH is the
# environment's own `bin` only), so no host RUSTFLAGS, CARGO_*, PYTHON* or
# XZ_OPT reaches the tools. The rust environment sets a private CARGO_HOME.
vendor_pixi := "pixi run --manifest-path tools/vendor/pixi.toml --locked --clean-env"
vendor_filterer_version := "0.5.18"
vendor_filterer := "tools/vendor/.pixi/cargo-vendor-filterer-" + vendor_filterer_version + "/bin/cargo-vendor-filterer"

# Regenerate `src/rust/vendor.tar.xz`, the offline vendored Rust dependency
# tree used for CRAN builds (see `Makevars.in` / `tools/config.R`). It is not
# in git: a build without it downloads the crates, as CI does. Run this
# after bumping any Rust dependency in `src/rust/Cargo.toml` -- especially
# the rattler family, which TODO.md says to bump together. Filters vendored
# crates down to the platforms rattlerthis actually ships for and to
# `native-tls` (not `rustls`), then minimizes the tree to the files a build
# reads (`tools/vendor-minimize.py`); see PLAN.md "Vendoring and CRAN size"
# and "Vendor minimization" for why each step is safe.
# Requires network access (fetches crate sources), `pixi`, and on macOS the
# Xcode command line tools (to link cargo-vendor-filterer once). Every tool
# that writes the tree or the archive runs from the pinned pixi environments
# in tools/vendor/ (`vendor_pixi`): cargo, cargo-vendor-filterer, Python, GNU
# tar and xz. So the same `Cargo.lock` and tools/vendor/pixi.lock give the
# same bytes on every machine. The run records the result in
# tools/vendor/vendor-record.txt (commit it); `just vendor-report` compares
# a tarball against that record. `vendor-tarball` is this generation step
# alone (the cran-path CI workflow runs it and compares the record);
# `update-vendor` adds the verification builds, which use this machine's own
# toolchain and R, as a user's install would.
vendor-tarball: _vendor-filterer
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  work_dir="$(\mktemp -d)";
  trap '\rm -rf "${work_dir}"' EXIT;
  \builtin echo "Vendoring (platform-filtered, no-dev, default features)...";
  # Windows triples must match the `.windows_target` branches in
  # tools/config.R. `i686-pc-windows-gnu` is deliberately absent: DESCRIPTION
  # requires R >= 4.2, which dropped 32-bit Windows, and including it pulls
  # back the ~52MB winapi-i686 import libraries for nothing.
  # The --exclude-crate-path entries strip directories that are never
  # compiled when a crate is built *as a dependency* (cargo only builds the
  # lib/build targets): test suites, benchmarks, examples, bundled test
  # fixtures, and CI config. ~31MB unpacked (~16%) at the time of adding.
  # The tool rewrites each crate's .cargo-checksum.json to match, which is
  # what makes this safe -- hand-deleting the same files would fail cargo's
  # vendor checksum verification. The offline rebuild below is the guard
  # against a crate that needs one of these at build time -- not
  # hypothetical: `*#docs` broke `fancy-regex`, whose lib.rs does
  # `#![doc = include_str!("../docs/...")]`, making its docs a compile
  # input. Anything added here must survive that rebuild.
  #
  # One run per platform, merged below. With several --platform flags,
  # cargo-vendor-filterer (0.5.18) applies --keep-dep-kinds to the host's
  # dependency graph only, so every crate that only another platform needs
  # (security-framework on macOS; schannel, windows-sys and the windows
  # import libraries on Windows) came out as an empty stub. The Linux
  # offline rebuild below cannot see that; the macOS and Windows builds
  # failed. A single-platform run filters correctly.
  platforms=(
    x86_64-unknown-linux-gnu
    aarch64-unknown-linux-gnu
    x86_64-apple-darwin
    aarch64-apple-darwin
    x86_64-pc-windows-gnu
    x86_64-pc-windows-gnullvm
    aarch64-pc-windows-gnullvm
  );
  for platform in "${platforms[@]}"; do
    \builtin echo "  ${platform}";
    {{ vendor_pixi }} -e rust '{{ vendor_filterer }}' vendor-filterer \
      --manifest-path=src/rust/Cargo.toml \
      --platform="${platform}" \
      --keep-dep-kinds=no-dev \
      --exclude-crate-path='*#tests' \
      --exclude-crate-path='*#test-macros' \
      --exclude-crate-path='*#benches' \
      --exclude-crate-path='*#examples' \
      --exclude-crate-path='*#test-data' \
      --exclude-crate-path='*#testdata' \
      --exclude-crate-path='*#test_data' \
      --exclude-crate-path='*#fuzz' \
      --exclude-crate-path='*#ci' \
      --exclude-crate-path='*#.github' \
      "${work_dir}/per-platform/${platform}" > "${work_dir}/vendor-config.toml";
  done;
  # Every run holds the same crate directories, each either a full copy or
  # a stub (only Cargo.toml and an empty src/lib.rs). The merge keeps a full
  # copy whole, so its .cargo-checksum.json still matches its files. Then it
  # fails if a crate that any platform builds is missing or still a stub:
  # the check the Linux-only rebuild cannot make. The crates come from
  # `cargo tree --target`, which resolves features as a real build does
  # (`cargo metadata` unifies them across targets and dependency kinds, and
  # so lists crates that no build compiles). The trees are listed first, in
  # the rust environment, so the Python step runs no host `cargo`. Default
  # features and all features: the two builds verified below.
  \mkdir -p "${work_dir}/trees";
  for platform in "${platforms[@]}"; do
    for features in default all; do
      feature_args=();
      if [[ "${features}" == all ]]; then feature_args=(--all-features); fi;
      {{ vendor_pixi }} -e rust cargo tree --offline --manifest-path src/rust/Cargo.toml \
        --target "${platform}" --edges no-dev --prefix none --format '{p}' "${feature_args[@]}" \
        > "${work_dir}/trees/${platform}-${features}.txt";
    done;
  done;
  {{ vendor_pixi }} -e python python -I -c '
  import hashlib, json, os, re, shutil, sys
  out, trees, root = sys.argv[1:4]
  platforms = sorted(os.listdir(root))
  empty = hashlib.sha256(b"").hexdigest()
  def is_stub(path):
      with open(os.path.join(path, ".cargo-checksum.json")) as f:
          files = json.load(f)["files"]
      return set(files) == {"Cargo.toml", "src/lib.rs"} and files["src/lib.rs"] == empty
  names = sorted({n for p in platforms for n in os.listdir(os.path.join(root, p))})
  os.makedirs(out)
  for name in names:
      copies = [os.path.join(root, p, name) for p in platforms]
      copies = [c for c in copies if os.path.isdir(c)]
      full = [c for c in copies if not is_stub(c)]
      shutil.copytree((full or copies)[0], os.path.join(out, name), symlinks=True)
  def vendored_version(path):
      with open(os.path.join(path, "Cargo.toml")) as f:
          found = re.search(r"\[package\][^\[]*?^version = \"([^\"]+)\"", f.read(), re.M)
      return found.group(1) if found else None
  def vendor_dir(pkg):
      for d in (pkg["name"] + "-" + pkg["version"], pkg["name"]):
          path = os.path.join(out, d)
          if os.path.isdir(path) and vendored_version(path) == pkg["version"]:
              return path
      return None
  bad = []
  for platform in platforms:
      for features in ("default", "all"):
          with open(os.path.join(trees, platform + "-" + features + ".txt")) as f:
              tree = f.read()
          for line in set(tree.splitlines()):
              found = re.match(r"(\S+) v(\S+)(?: \((\S+)\))?", line)
              # Skip the local package itself: a path source.
              if found is None or (found.group(3) or "").startswith("/"):
                  continue
              pkg = {"name": found.group(1), "version": found.group(2)}
              path = vendor_dir(pkg)
              if path is None or is_stub(path):
                  bad.append(platform + ": " + pkg["name"] + " " + pkg["version"])
  bad = sorted(set(bad))
  print("Merged", len(names), "crates from", len(platforms), "platform runs.")
  if bad:
      print("Needed but missing or stubbed:", *sorted(bad), sep="\n  ")
      sys.exit(1)
  ' "${work_dir}/vendor" "${work_dir}/trees" "${work_dir}/per-platform";
  # Minimize: delete what no supported build reads (dead `cfg` modules,
  # non-source files, winapi import libraries it does not link). The
  # features of each crate come from `cargo metadata --all-features`, the
  # union over every build. The second run is the idempotency guard: it must
  # find nothing left to delete.
  \builtin echo "Minimizing the vendored tree...";
  {{ vendor_pixi }} -e rust cargo metadata --format-version 1 --all-features --locked \
    --manifest-path src/rust/Cargo.toml > "${work_dir}/metadata.json";
  {{ vendor_pixi }} -e python python -I tools/vendor-minimize.py "${work_dir}/vendor" \
    --metadata "${work_dir}/metadata.json" --report "${work_dir}/minimize-report.tsv";
  {{ vendor_pixi }} -e python python -I tools/vendor-minimize.py "${work_dir}/vendor" \
    --metadata "${work_dir}/metadata.json" --check > /dev/null;
  # Capture the source-replacement config cargo emits rather than keeping a
  # hand-written one: with extendr pinned to a git rev there is now a
  # `[source."git+https://github.com/extendr/extendr?rev=..."]` stanza
  # alongside `[source.crates-io]`, and an offline build fails without it.
  # Rewrite the absolute temp path back to the relative `vendor` dir the
  # Makevars recipes extract to.
  \sed "s|directory = .*|directory = \"vendor\"|" "${work_dir}/vendor-config.toml" \
    > src/rust/vendor-config.toml;
  \builtin echo "Compressing (reproducible archive)...";
  just _vendor-archive "${work_dir}" src/rust/vendor.tar.xz;
  just _vendor-record "${work_dir}/vendor" > tools/vendor/vendor-record.txt;

# Regenerate the vendored tarball (`vendor-tarball`), then build it offline on
# this machine and report its size and checksum.
update-vendor: vendor-tarball
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  \builtin echo "Verifying offline builds against the regenerated tarball...";
  just verify-vendor;
  just vendor-report;
  \builtin echo "Review and commit the Cargo.lock diff and tools/vendor/vendor-record.txt;";
  \builtin echo "vendor.tar.xz stays out of git (.gitignore).";
  \builtin echo "Before a CRAN submission, also run \`just check-vendor-targets\` and an";
  \builtin echo "\`R CMD INSTALL\` of the built package on macOS and Windows (PLAN.md).";

# Write DIR/vendor as a reproducible `.tar.xz` at OUT: names sorted, times,
# owners and modes fixed, one xz thread (multi-threaded xz splits the input
# into blocks, which costs ratio and makes the bytes depend on the machine),
# and a dictionary that covers the whole tree. GNU tar and xz come from the
# pinned `archive` environment: the same tree gives the same bytes on every
# machine. Decompressing needs about 200MB of memory.
_vendor-archive dir out:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  {{ vendor_pixi }} -e archive tar -C '{{ dir }}' --sort=name --mtime='@0' --owner=0 --group=0 \
    --numeric-owner --mode='u+rwX,go+rX,go-w' --format=gnu -cf - vendor \
    | {{ vendor_pixi }} -e archive xz -T1 --lzma2=preset=9e,dict=192MiB > '{{ out }}.tmp';
  \mv '{{ out }}.tmp' '{{ out }}';

# Print the reproducibility record of the unpacked vendor directory DIR and
# of src/rust/vendor.tar.xz: the Cargo.lock, pixi.lock, tree and archive
# checksums and the tool versions. The tree checksum is the sha256 of a
# sorted list of `<sha256 of file>  <mode>  <path>` lines (mode `x` for an
# executable file, `l` for a symlink, hashed by target): it compares two
# trees by content, whatever produced the archive.
_vendor-record dir:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  {{ vendor_pixi }} -e python python -I -c '
  import hashlib, os, sys
  vendor, archive, cargo_lock, pixi_lock = sys.argv[1:5]
  def sha(path):
      h = hashlib.sha256()
      with open(path, "rb") as f:
          for block in iter(lambda: f.read(1 << 20), b""):
              h.update(block)
      return h.hexdigest()
  lines = []
  for root, dirs, files in os.walk(vendor):
      dirs.sort()
      for name in files + [d for d in dirs if os.path.islink(os.path.join(root, d))]:
          path = os.path.join(root, name)
          rel = os.path.relpath(path, vendor).replace(os.sep, "/")
          if os.path.islink(path):
              digest, mode = hashlib.sha256(os.readlink(path).encode()).hexdigest(), "l"
          else:
              digest, mode = sha(path), "x" if os.access(path, os.X_OK) else "-"
          lines.append(digest + "  " + mode + "  " + rel + "\n")
  lines.sort(key=lambda l: l.split("  ", 2)[2].encode())
  print("# Written by `just update-vendor`; checked by `just vendor-report`.")
  print("# Same Cargo.lock and pixi.lock => same tree and archive checksums.")
  print("cargo_lock_sha256", sha(cargo_lock))
  print("pixi_lock_sha256", sha(pixi_lock))
  print("tree_sha256", hashlib.sha256("".join(lines).encode()).hexdigest())
  print("tree_files", len(lines))
  print("archive_sha256", sha(archive))
  print("archive_bytes", os.path.getsize(archive))
  ' '{{ dir }}' src/rust/vendor.tar.xz src/rust/Cargo.lock tools/vendor/pixi.lock;
  \builtin echo "tool cargo $({{ vendor_pixi }} -e rust cargo --version | \cut -d' ' -f2)";
  \builtin echo "tool cargo-vendor-filterer $({{ vendor_pixi }} -e rust '{{ vendor_filterer }}' vendor-filterer --version | \cut -d' ' -f2)";
  \builtin echo "tool python $({{ vendor_pixi }} -e python python -I -c 'import platform; print(platform.python_version())')";
  \builtin echo "tool tar $({{ vendor_pixi }} -e archive tar --version | \head -1 | \awk '{print $NF}')";
  \builtin echo "tool xz $({{ vendor_pixi }} -e archive xz --version | \head -1 | \awk '{print $NF}')";

# Build the pinned cargo-vendor-filterer into tools/vendor/.pixi (not on
# conda-forge) with the pinned Rust; no-op when it is already there. The
# build does not use --clean-env: on macOS the linker is Xcode's, in
# /usr/bin. `--locked` fixes the tool's own dependency versions.
_vendor-filterer:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  if [[ -x '{{ vendor_filterer }}' ]]; then \builtin exit 0; fi;
  \builtin echo "Building cargo-vendor-filterer {{ vendor_filterer_version }} (pinned)...";
  pixi run --manifest-path tools/vendor/pixi.toml --locked -e rust \
    cargo install cargo-vendor-filterer --version '{{ vendor_filterer_version }}' --locked \
    --root 'tools/vendor/.pixi/cargo-vendor-filterer-{{ vendor_filterer_version }}';

# Minimize an unpacked vendor directory in place (idempotent; a second run
# deletes nothing). METADATA is `cargo metadata --format-version 1
# --all-features` JSON; without it, it is generated from src/rust/Cargo.toml.
# `update-vendor` runs this step itself; this recipe is for trying the
# minimizer on a tree by hand. Writes a TSV of what it deleted to REPORT.
vendor-minimize vendor_dir metadata='' report='':
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  meta='{{ metadata }}';
  if [[ -z "${meta}" ]]; then
    meta="$(\mktemp)"; trap '\rm -f "${meta}"' EXIT;
    {{ vendor_pixi }} -e rust cargo metadata --format-version 1 --all-features --locked \
      --manifest-path src/rust/Cargo.toml > "${meta}";
  fi;
  report_args=();
  if [[ -n '{{ report }}' ]]; then report_args=(--report '{{ report }}'); fi;
  {{ vendor_pixi }} -e python python -I tools/vendor-minimize.py '{{ vendor_dir }}' --metadata "${meta}" "${report_args[@]}";
  {{ vendor_pixi }} -e python python -I tools/vendor-minimize.py '{{ vendor_dir }}' --metadata "${meta}" --check > /dev/null;
  \builtin echo "Idempotency check passed: a second run deletes nothing.";

# Build the Rust library offline from `src/rust/vendor.tar.xz` on this
# machine: debug default features, debug `--features wheels`, and the
# `--release` profile CRAN builds. Read-only for the repo: the tarball is
# unpacked into a temporary directory, never into `src/`. Run it on every
# OS you can before a release (Linux, macOS, Windows): it is the check that
# a platform's build finds every file it needs.
verify-vendor:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  if [[ ! -f src/rust/vendor.tar.xz ]]; then
    \builtin echo "src/rust/vendor.tar.xz is missing: run just update-vendor" >&2; \builtin exit 1;
  fi;
  work_dir="$(\mktemp -d)";
  trap '\rm -rf "${work_dir}"' EXIT;
  \tar xf src/rust/vendor.tar.xz -C "${work_dir}";
  \mkdir -p "${work_dir}/cargo-home";
  \sed "s|directory = .*|directory = \"${work_dir}/vendor\"|" src/rust/vendor-config.toml \
    > "${work_dir}/cargo-home/config.toml";
  for flags in "" "--features wheels" "--release"; do
    \builtin echo "== cargo build --offline --lib ${flags}";
    CARGO_HOME="${work_dir}/cargo-home" cargo build --offline --lib ${flags} \
      --manifest-path=src/rust/Cargo.toml --target-dir "${work_dir}/target";
  done;
  \builtin echo "verify-vendor: all offline builds succeeded.";

# Type-check the Rust library offline from `src/rust/vendor.tar.xz` for every
# shipped target that is not this machine (`cargo check --target T
# --keep-going`, default and all features). Catches a vendored file that only
# another platform needs ("couldn't find file", E0583). Crates whose build
# script needs a C cross compiler (zstd-sys; openssl-sys for Linux) fail
# here, which is expected; the recipe fails only on a missing-file error.
# Needs `rustup`: without one on PATH it installs a private one (with the
# targets' standard libraries) into TOOLCHAIN_DIR, which later runs reuse.
check-vendor-targets toolchain_dir=(env_var_or_default("XDG_CACHE_HOME", env_var("HOME") / ".cache") / "rattlerthis-rustup"):
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  targets=(
    x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu
    x86_64-apple-darwin aarch64-apple-darwin
    x86_64-pc-windows-gnu x86_64-pc-windows-gnullvm aarch64-pc-windows-gnullvm
  );
  if command -v rustup >/dev/null 2>&1; then
    rustup_bin="$(command -v rustup)";
  else
    export RUSTUP_HOME='{{ toolchain_dir }}/rustup' CARGO_HOME='{{ toolchain_dir }}/cargo';
    rustup_bin="${CARGO_HOME}/bin/rustup";
    if [[ ! -x "${rustup_bin}" ]]; then
      \builtin echo "Installing a private rustup into {{ toolchain_dir }}...";
      \mkdir -p '{{ toolchain_dir }}';
      \curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs -o '{{ toolchain_dir }}/rustup-init.sh';
      \sh '{{ toolchain_dir }}/rustup-init.sh' -y --no-modify-path --profile minimal --default-toolchain stable;
    fi;
    export PATH="${CARGO_HOME}/bin:${PATH}";
  fi;
  "${rustup_bin}" target add "${targets[@]}" >/dev/null;
  host="$(rustc -vV | \sed -n 's/^host: //p')";
  work_dir="$(\mktemp -d)";
  trap '\rm -rf "${work_dir}"' EXIT;
  \tar xf src/rust/vendor.tar.xz -C "${work_dir}";
  \mkdir -p "${work_dir}/cargo-home";
  \sed "s|directory = .*|directory = \"${work_dir}/vendor\"|" src/rust/vendor-config.toml \
    > "${work_dir}/cargo-home/config.toml";
  status=0;
  for target in "${targets[@]}"; do
    [[ "${target}" == "${host}" ]] && continue;
    for flags in "" "--all-features"; do
      log="${work_dir}/${target}${flags}.log";
      CARGO_HOME="${work_dir}/cargo-home" cargo check --offline --lib --keep-going \
        --target "${target}" ${flags} --manifest-path=src/rust/Cargo.toml \
        --target-dir "${work_dir}/target" --message-format short > "${log}" 2>&1 || true;
      failed="$(\grep -oE "could not compile \`[^\`]+\`|failed to run custom build command for \`[^ \`]+" "${log}" \
        | \sed -E 's/.*`//' | \sort -u | \tr '\n' ' ')";
      if \grep -qE "couldn't find file|couldn't read|E0583|file not found for module" "${log}"; then
        \builtin echo "FAIL ${target} ${flags}: a vendored file is missing:";
        \grep -E "couldn't find file|couldn't read|E0583|file not found for module" "${log}" | \head -5;
        status=1;
      else
        \builtin echo "ok   ${target} ${flags:-(default)}; not checked (cross C toolchain): ${failed:-none}";
      fi;
    done;
  done;
  \builtin exit "${status}";

# Size, checksum and largest crates of `src/rust/vendor.tar.xz` (read-only).
vendor-report:
  #!/usr/bin/env bash
  \builtin set -euo pipefail;
  f=src/rust/vendor.tar.xz;
  if [[ ! -f "${f}" ]]; then \builtin echo "${f} is missing: run just update-vendor" >&2; \builtin exit 1; fi;
  work_dir="$(\mktemp -d)";
  trap '\rm -rf "${work_dir}"' EXIT;
  \tar xf "${f}" -C "${work_dir}";
  sha="$( (command -v sha256sum >/dev/null && sha256sum "${f}" || shasum -a 256 "${f}") | \cut -d' ' -f1)";
  lock_sha="$( (command -v sha256sum >/dev/null && sha256sum src/rust/Cargo.lock || shasum -a 256 src/rust/Cargo.lock) | \cut -d' ' -f1)";
  \builtin echo "vendor.tar.xz: $(\wc -c < "${f}" | \tr -d ' ') bytes, sha256 ${sha}";
  \builtin echo "Cargo.lock sha256 ${lock_sha}";
  \builtin echo "crates: $(\ls "${work_dir}/vendor" | \wc -l | \tr -d ' '), unpacked: $(\du -sh "${work_dir}/vendor" | \cut -f1)";
  \builtin echo "largest crates (unpacked):";
  (\cd "${work_dir}/vendor" && \du -sk -- * | \sort -rn | \head -10 | \awk '{printf "  %7.1fMB %s\n", $1/1024, $2}');
  # Compare with the committed record. A different archive_sha256 with the
  # same tree_sha256 means the same files packed by other tar/xz builds.
  record=tools/vendor/vendor-record.txt;
  if [[ ! -f "${record}" ]]; then
    \builtin echo "${record} is missing: run just update-vendor" >&2; \builtin exit 1;
  fi;
  just _vendor-record "${work_dir}/vendor" > "${work_dir}/record.txt";
  if \diff -u "${record}" "${work_dir}/record.txt" > "${work_dir}/record.diff"; then
    \builtin echo "Matches ${record} (tree, archive, Cargo.lock, pixi.lock and tool versions).";
  else
    \builtin echo "Differs from ${record}:";
    \grep -E '^[-+][a-z]' "${work_dir}/record.diff";
    \builtin exit 1;
  fi;

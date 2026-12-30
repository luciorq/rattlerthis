# PLAN: PyPI packages in rattler environments

## Overview

How the rattler backend installs PyPI packages (the `pip:` section of an
environment YAML file, and later the PyPI packages of a `pixi.lock`), and
what it takes from pixi's approach.

## Current behavior (checked 2026-11-21)

- `pip` is added next to `python`, as libmamba's
  `add_pip_as_python_dependency` does (`pip_request()` and the repodata
  side in `src/rust/src/install.rs`). So `condathis::list_packages()`
  reads PyPI packages the same way for `method = "micromamba"` and
  `method = "rattler"`: with `pip` in the environment, rows keep the
  metadata name and pip's platform.
- A `pip:` section is installed by the environment's own tools
  (`R/rattler_pip.R`): `<python> -m pip install -r <file>`, or
  `<uv> pip install -r <file>` when the file lists `uv`, as micromamba
  does. No `uv` is linked into the package.

### Fix (2026-11-21): the pip step names the environment

Since condathis `cd17df6`, the `base_env` that condathis gives a command
sets `CONDA_DEFAULT_ENV` to `""`. `rattler_run_pip_step()` applied only
`rattler_activation()`, which does not set it, and uv (0.13) takes a conda
prefix with a set but empty `CONDA_DEFAULT_ENV` for a base environment:
`uv pip install` stopped with "No virtual environment found" (unset, or
set to the name or the prefix, all work). The step now sets
`CONDA_DEFAULT_ENV` and `CONDA_PROMPT_MODIFIER` from
`rattler_dir_env_name()`, as `rattler_resolve_run_in_prefix()` does for
`run()` and as libmamba's activation does. Test: "the pip steps name the
environment in CONDA_DEFAULT_ENV" (`test-hooks.R`).

## Decision (2026-11-21): no uv crates; reuse pixi's ideas, not its code

pixi (checked at v0.84, `main`) links uv as a library: 32 `uv-*` crates
from crates.io pinned at `0.0.99`, plus `[patch.crates-io]` entries for
`version-ranges` (astral-sh's pubgrub fork) and `reqwest-middleware`
(<https://github.com/prefix-dev/pixi/blob/main/Cargo.toml>, crate
`pixi_install_pypi`). It solves conda first, maps the conda packages to
PyPI names (prefix.dev mapping, then a same-name rule for conda-forge),
excludes them from the PyPI step, and solves the rest with uv against the
environment's interpreter. PyPI packages it installed carry its own
`INSTALLER` value, so it can uninstall stale ones; locked PyPI packages
are `rattler_lock` records in `pixi.lock`
(<https://pixi.prefix.dev/latest/concepts/conda_pypi/>).

rattlerthis does not do the same:

- uv's crates other than `uv` and `uv-build` "provide no stability
  guarantees. The Rust interface is considered internal and unstable"
  (<https://docs.astral.sh/uv/reference/policies/versioning/>). Exact pins
  plus pixi's patches would be a standing maintenance cost.
- The vendored crate tarball is already the CRAN constraint (see the main
  PLAN.md, "Vendoring and CRAN size"); even the wheel installer is behind
  the off-by-default `wheels` feature. uv's crate graph would multiply the
  build time and the tarball.
- rattler has no PyPI or uv crate to inherit.

What is kept or planned instead:

1. **uv from conda-forge (done).** Listing `uv` in the environment file
   gives uv's speed through the environment's own `uv` binary.
2. **Locked PyPI packages from `pixi.lock` (planned).** A locked PyPI
   package has an exact wheel URL and hash, so it needs no resolver. The
   wheel installer of `src/rust/src/wheel.rs` (download, check, PEP 427
   placement, entry points) can install them. Goes with the existing
   follow-up "read pixi.lock through `rattler_lock`". Needs the `wheels`
   feature, or a smaller part of it in the default build; a locked sdist
   (no wheel) needs a build step and is out of scope at first.
3. **Conda packages not overridden by the `pip:` section (optional).**
   pip and uv already see conda-installed distributions (their
   `.dist-info`), so they do not reinstall a satisfied requirement. A
   check that warns when the `pip:` section would replace a conda package
   could reuse pixi's same-name rule.

The user agreed with this direction on 2026-11-21.

# TODO: PyPI packages in rattler environments

See PLAN.md.

- [x] Check whether the rattler backend adds `pip` next to `python`: yes,
  as libmamba (`src/rust/src/install.rs`).
- [x] Confirm with a real environment (2026-11-21, Linux, uv 0.13.9,
  pip 26.2.2): `pip:` section with and without `uv`; `list_packages()`
  gives the same rows for both backends (`PyJWT`, `linux-x86_64`, `pypi`),
  the `INSTALLER` is `pip` or `uv` as expected, and the user's registry is
  unchanged.
- [x] Fixed on the way: with `uv` listed, the rattler `pip:` step failed
  ("No virtual environment found"); see PLAN.md.
- [ ] Design: install the PyPI packages of a `pixi.lock` through
  `rattler_lock` and the wheel installer (scope of the `wheels` feature in
  the default build; vendored size).
- [ ] Optional: warn when a `pip:` section would replace a conda package.

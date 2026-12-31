# Note: Any variables prefixed with `.` are used for text
# replacement in the Makevars.in and Makevars.win.in

# WebAssembly (webR, which r-universe builds binaries for) is not supported,
# and the package installs there without its Rust library instead of
# failing to build. rattler cannot be compiled for
# `wasm32-unknown-emscripten`: its HTTP stack needs tokio's `net` feature,
# and `mio` stops with "This wasm target is unsupported by mio" (checked
# with `cargo check --target wasm32-unknown-emscripten`, 2026-11-05). It
# could not run either: webR cannot start the processes that condathis runs
# in an environment. So, on webR, `src/Makevars` builds only
# `src/wasm/init.c`, no Rust toolchain is needed or checked, and
# `.onLoad()` registers a backend that is never available and explains why
# (see `new_backend_rattler()`). This runs before every other check, so
# none of them can fail the webR build.
if (identical(R.version$platform, "wasm32-unknown-emscripten")) {
  message(
    "rattlerthis does not support WebAssembly (webR): building without ",
    "its Rust library. The \"rattler\" backend of condathis is not ",
    "available in this build."
  )
  con <- file("src/Makevars", open = "wb")
  writeLines(
    c(
      "# Written by tools/config.R for WebAssembly (webR): no Rust library.",
      "OBJECTS = wasm/init.o"
    ),
    con,
    sep = "\n"
  )
  close(con)
  quit(save = "no", status = 0L)
}

# On Linux, TLS is provided by `native-tls` linking system OpenSSL via
# `openssl-sys`, which needs `pkg-config` and OpenSSL's *development*
# headers (not just the runtime shared library) at build time -- see
# PLAN.md "Vendoring and CRAN size" for why `native-tls` instead of
# `rustls`. macOS/Windows use their own native TLS (Secure Transport /
# SChannel) and need nothing extra here. Checked before anything else so a
# missing system dependency fails fast with an actionable message instead
# of surfacing as a wall of `cargo`/`openssl-sys` build-script output deep
# in the Rust compile log.
if (Sys.info()[["sysname"]] == "Linux") {
  pkg_config_found <- nzchar(Sys.which("pkg-config"))
  openssl_found <- pkg_config_found &&
    system2("pkg-config", c("--exists", "openssl"), stdout = FALSE, stderr = FALSE) == 0L
  if (!openssl_found) {
    stop(
      "rattlerthis needs `pkg-config` and OpenSSL development headers to ",
      "build on Linux (used for TLS via `native-tls`). Install them, e.g.:\n",
      "  Debian/Ubuntu: sudo apt-get install -y pkg-config libssl-dev\n",
      "  Fedora/RHEL:   sudo dnf install -y pkg-config openssl-devel\n",
      "  Alpine:        sudo apk add pkgconfig openssl-dev\n",
      "then retry. See DESCRIPTION's SystemRequirements.",
      call. = FALSE
    )
  }
}

# check the packages MSRV first
source("tools/msrv.R")

# check DEBUG and NOT_CRAN environment variables
env_debug <- Sys.getenv("DEBUG")
env_not_cran <- Sys.getenv("NOT_CRAN")

# check if the vendored zip file exists
vendor_exists <- file.exists("src/rust/vendor.tar.xz")

is_not_cran <- env_not_cran != ""
is_debug <- env_debug != ""

if (is_debug) {
  # if we have DEBUG then we set not cran to true
  # CRAN is always release build
  is_not_cran <- TRUE
  message("Creating DEBUG build.")
}

if (!is_not_cran) {
  message("Building for CRAN.")
}

# we set cran flags only if NOT_CRAN is empty and if
# the vendored crates are present.
.cran_flags <- ifelse(
  !is_not_cran && vendor_exists,
  "-j 2 --offline",
  ""
)

# when DEBUG env var is present we use `--debug` build
.profile <- ifelse(is_debug, "", "--release")
.clean_targets <- ifelse(is_debug, "", "$(TARGET_DIR)")

# Whether to regenerate `R/extendr-wrappers.R` during the build.
#
# The generated file is committed to the repo, so regenerating it during
# `R CMD INSTALL` is redundant for an end-user install and actively harmful
# on CRAN: it writes *into the package source tree*, which CRAN discourages
# and which fails outright when the source is unpacked read-only. It also
# costs an extra compile+link of `rust/document.c` for no benefit.
#
# So: regenerate only for development builds (NOT_CRAN/DEBUG, which is what
# `devtools::load_all()` and `just document` set), and on CRAN just use the
# committed wrappers. Keeping the committed file in sync is a dev-time
# responsibility -- `just document` regenerates it, and any change to an
# `#[extendr]` signature that isn't re-documented shows up as a mismatch
# between `R/extendr-wrappers.R` and the compiled symbols.
.document_flag <- ifelse(is_not_cran, "1", "")

# The rextendr template's webR branches (a `--target`, the target
# directory in LIBDIR and `panic = "abort"`) are gone: webR stops at the top
# of this file and never builds the Rust library. The placeholders stay, so
# `Makevars.in` matches the template.
cfg <- if (is_debug) "debug" else "release"

# used to replace @LIBDIR@
.libdir <- cfg

# used to replace @TARGET@ and @PANIC_EXPORTS@ (both used only by the
# template's webR build)
.target <- ""
.panic_exports <- ""

# read in the Makevars.in file checking
is_windows <- .Platform[["OS.type"]] == "windows"

# Rust target triple to build for on Windows. Picked from what R itself was
# built as/with rather than hardcoded, because Rtools' toolchain differs
# across R versions and architectures:
#   - Windows on ARM64 (R 4.6+) needs `aarch64-pc-windows-gnullvm`
#   - Rtools built with clang (UCRT/LLVM) needs `x86_64-pc-windows-gnullvm`;
#     matching the CRT matters, a gnu/gnullvm mismatch shows up as duplicate
#     symbols or runtime crashes rather than a clean link error
#   - 32-bit R (pre-4.2) needs `i686-pc-windows-gnu`
#   - everything else is the classic `x86_64-pc-windows-gnu`
# These four triples are also what `just update-vendor` filters the vendored
# crate tree to, so keep the two lists in sync. Mirrors the upstream rextendr
# dev template.
.windows_target <- if (grepl("aarch", R.version$platform)) {
  "aarch64-pc-windows-gnullvm"
} else if (grepl("clang", Sys.getenv("R_COMPILED_BY"))) {
  "x86_64-pc-windows-gnullvm"
} else if (grepl("i386", R.version$platform)) {
  "i686-pc-windows-gnu"
} else {
  "x86_64-pc-windows-gnu"
}

# Linker flags for the DLL (`@LINK_FLAGS@`, Windows only). Since 1.101 Rust
# uses the native thread-local storage of Windows on `*-windows-gnu`, which
# GNU ld before 2.44 corrupts (https://sourceware.org/bugzilla/show_bug.cgi?id=31092):
# the package builds and loads, and R dies with an access violation at the
# first call into Rust. Rtools45 has ld 2.43.1. For that combination only,
# link with the LLD that ships with rustc, or stop if it is not there: a
# failed build is better than a package that crashes R. An Rtools with a
# newer ld needs no change here. `aarch64-pc-windows-gnullvm` already links
# with LLD. See https://github.com/extendr/extendr/issues/1206.
.link_flags <- ""
if (
  is_windows &&
    grepl("-windows-gnu$", .windows_target) &&
    utils::compareVersion(current_rust_version, "1.101") >= 0
) {
  r_bin <- shQuote(file.path(R.home("bin"), "R.exe"))
  cc <- utils::tail(system(paste(r_bin, "CMD config CC"), intern = TRUE), 1L)
  ld_line <- utils::head(
    suppressWarnings(
      system(paste(cc, "-Wl,--version"), intern = TRUE, ignore.stderr = TRUE)
    ),
    1L
  )
  ld_version <- if (length(ld_line) == 1L && grepl("^GNU ld", ld_line)) {
    sub("^GNU ld .*[ ]([0-9]+[.][0-9]+[0-9.]*).*$", "\\1", ld_line)
  } else {
    ""
  }

  if (!grepl("^[0-9]+[.][0-9.]+$", ld_version)) {
    message(
      "The version of GNU ld is unknown: linking with the default linker. ",
      "Rust ", current_rust_version, " needs GNU ld 2.44 or later."
    )
  } else if (utils::compareVersion(ld_version, "2.44") < 0) {
    # LLD is under the platform rustc runs on, not the one it builds for.
    rustc_info <- system("rustc -vV", intern = TRUE)
    rust_host <- trimws(
      sub("^host:", "", grep("^host:", rustc_info, value = TRUE))
    )
    rust_sysroot <- trimws(system("rustc --print sysroot", intern = TRUE))
    lld_dir <- file.path(
      gsub("\\", "/", rust_sysroot, fixed = TRUE),
      "lib/rustlib",
      rust_host,
      "bin/gcc-ld"
    )
    if (!file.exists(file.path(lld_dir, "ld.lld.exe"))) {
      stop(
        "Rust ", current_rust_version, " needs GNU ld 2.44 or later on ",
        "Windows, but Rtools has ", ld_version, ", and the linker that comes ",
        "with Rust was not found in:\n  ", lld_dir, "\n",
        "Install Rust with rustup (https://rustup.rs), which includes it, ",
        "or use Rust 1.100.",
        call. = FALSE
      )
    }
    message(
      "GNU ld ", ld_version, " is older than 2.44: linking with the LLD of ",
      "Rust ", current_rust_version, "."
    )
    # Quoted for the shell, with `$` and `#` escaped for make.
    lld_dir <- gsub("$", "$$", lld_dir, fixed = TRUE)
    lld_dir <- gsub("#", "\\#", lld_dir, fixed = TRUE)
    .link_flags <- sprintf("-fuse-ld=lld \"-B%s\"", lld_dir)
  }
}

# if windows we replace in the Makevars.win.in
mv_fp <- ifelse(
  is_windows,
  "src/Makevars.win.in",
  "src/Makevars.in"
)

# set the output file
mv_ofp <- ifelse(
  is_windows,
  "src/Makevars.win",
  "src/Makevars"
)

# delete the existing Makevars{.win/.wasm}
if (file.exists(mv_ofp)) {
  message("Cleaning previous `", mv_ofp, "`.")
  invisible(file.remove(mv_ofp))
}

# read as a single string
mv_txt <- readLines(mv_fp)

# replace placeholder values
new_txt <- gsub("@CRAN_FLAGS@", .cran_flags, mv_txt) |>
  gsub("@PROFILE@", .profile, x = _) |>
  gsub("@DOCUMENT_FLAG@", .document_flag, x = _) |>
  gsub("@WINDOWS_TARGET@", .windows_target, x = _) |>
  gsub("@CLEAN_TARGET@", .clean_targets, x = _) |>
  gsub("@LIBDIR@", .libdir, x = _) |>
  gsub("@TARGET@", .target, x = _) |>
  gsub("@PANIC_EXPORTS@", .panic_exports, x = _) |>
  gsub("@LINK_FLAGS@", .link_flags, x = _, fixed = TRUE)

message("Writing `", mv_ofp, "`.")
con <- file(mv_ofp, open = "wb")
writeLines(new_txt, con, sep = "\n")
close(con)

message("`tools/config.R` has finished.")

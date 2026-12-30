#!/usr/bin/env python3
"""Minimize a cargo vendor directory to what the shipped builds compile.

Usage:
    vendor-minimize.py VENDOR_DIR --metadata METADATA_JSON [--check] [--report FILE]

VENDOR_DIR is a `cargo vendor` directory (one subdirectory per crate, each
with a `.cargo-checksum.json`). METADATA_JSON is the output of
`cargo metadata --format-version 1 --all-features --locked` for the package
that the directory was vendored for; it gives the features that each crate
version is built with.

The tool deletes files that no supported build of rattlerthis reads, cuts
what no build compiles out of the remaining Rust files, then rewrites each
crate's `.cargo-checksum.json` so cargo's offline vendor verification still
passes. It is idempotent: a second run on its own output
changes nothing (`--check` exits with status 1 if it would delete or edit
anything).
See `.github/devdocs/feat-initial-impl/PLAN.md`, "Vendor minimization", for
the rules and why each one is safe. In short, a file is deleted only when:

1. Rust module pruning: it is a module file that rustc can only load through
   `mod` declarations whose `cfg` is false for every supported target (and
   the Windows MSVC hosts that compile build scripts), with the crate's
   resolved features. Unknown cfgs count as possibly true.
2. Non-source pruning: it is not Rust source, not a manifest, not a license
   or notice, not named by any string literal in the crate's remaining Rust
   code, and (for crates with a build script) a documentation or metadata
   file.
3. winapi import libraries: it is a `libwinapi_*.a` that winapi's build
   script would not link, given the headers its enabled features include.

And inside each remaining Rust file that no string literal names (a file
named by a literal may be read as data, so it stays byte for byte):

4. In-file pass: items whose `cfg` is false for every target (all
   `#[cfg(test)]` code, `#[test]`/`#[bench]` functions, code for platforms
   that are not shipped) are cut out of module, `impl`, `trait` and
   `extern` bodies; comments are removed except those that carry a
   copyright, license or attribution notice (Apache-2.0 section 4(c));
   doc comments and `#[doc = ..]` attributes are removed unless the crate
   depends on a proc macro that reads them (displaydoc and others);
   whitespace between tokens is collapsed (never inside literals). Every
   edited file starts with a one-line notice that it was modified
   (Apache-2.0 section 4(b)). A self-check re-lexes each result: its code
   tokens must be exactly the input's minus the removed spans, or the
   file is left unchanged.

Only the Python standard library is used (3.11 or newer, for tomllib).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import tomllib
from dataclasses import dataclass, field

# ---------------------------------------------------------------------------
# Targets
# ---------------------------------------------------------------------------

# The targets the vendored tree is filtered for (`just update-vendor`), plus
# the Windows MSVC hosts: on Windows on ARM64 and with an MSVC rustup host,
# build scripts and proc macros are compiled for the host, so their cfgs are
# evaluated for those triples too. A cfg must be false for all of them before
# anything it guards is deleted.
TARGETS = {
    "x86_64-unknown-linux-gnu": dict(target_os="linux", target_arch="x86_64", target_env="gnu", target_family="unix", target_vendor="unknown", target_abi=""),
    "aarch64-unknown-linux-gnu": dict(target_os="linux", target_arch="aarch64", target_env="gnu", target_family="unix", target_vendor="unknown", target_abi=""),
    "x86_64-apple-darwin": dict(target_os="macos", target_arch="x86_64", target_env="", target_family="unix", target_vendor="apple", target_abi=""),
    "aarch64-apple-darwin": dict(target_os="macos", target_arch="aarch64", target_env="", target_family="unix", target_vendor="apple", target_abi=""),
    "x86_64-pc-windows-gnu": dict(target_os="windows", target_arch="x86_64", target_env="gnu", target_family="windows", target_vendor="pc", target_abi=""),
    "x86_64-pc-windows-gnullvm": dict(target_os="windows", target_arch="x86_64", target_env="gnu", target_family="windows", target_vendor="pc", target_abi="llvm"),
    "aarch64-pc-windows-gnullvm": dict(target_os="windows", target_arch="aarch64", target_env="gnu", target_family="windows", target_vendor="pc", target_abi="llvm"),
    "x86_64-pc-windows-msvc": dict(target_os="windows", target_arch="x86_64", target_env="msvc", target_family="windows", target_vendor="pc", target_abi=""),
    "aarch64-pc-windows-msvc": dict(target_os="windows", target_arch="aarch64", target_env="msvc", target_family="windows", target_vendor="pc", target_abi=""),
}
for _t in TARGETS.values():
    _t.update(target_pointer_width="64", target_endian="little")

# cfgs that only tools set: `cargo build` of a dependency never sets them.
# `test` is set only when the crate itself is compiled as a test harness,
# which never happens to a dependency; `doc`/`docsrs`/`doctest` only under
# rustdoc or docs.rs; `miri`/`clippy` only under those tools.
FALSE_CFGS = {"test", "doc", "doctest", "docsrs", "miri", "clippy"}

T, F, M = "true", "false", "maybe"


def t_and(values):
    values = list(values)
    if F in values:
        return F
    if all(v == T for v in values):
        return T
    return M


def t_or(values):
    values = list(values)
    if T in values:
        return T
    if all(v == F for v in values):
        return F
    return M


def t_not(value):
    return {T: F, F: T, M: M}[value]


# ---------------------------------------------------------------------------
# Lexer: just enough Rust to find attributes, `mod` items, braces and
# string literals, with comments, chars and lifetimes handled correctly.
# ---------------------------------------------------------------------------

@dataclass
class Tok:
    kind: str  # "ident", "str", "punct", "lit"
    value: str



class LexError(Exception):
    pass


_ESC = {"n": "\n", "t": "\t", "r": "\r", "0": "\0", "\\": "\\", '"': '"', "'": "'"}
_TOKEN_RE = re.compile(
    r"""
    (?P<ws>\s+)
  | (?P<line>//[^\n]*)
  | (?P<block>/\*)
  | (?P<raw>(?:b|c)?r(?P<hashes>\#*)")
  | (?P<str>(?:b|c)?"(?:[^"\\]|\\.)*")
  | (?P<char>b?'(?:[^'\\\n]|\\(?:x[0-9A-Fa-f]{2}|u\{[0-9A-Fa-f_]{1,6}\}|.))')
  | (?P<life>'[^\W\d]\w*)
  | (?P<ident>r\#(?=[^\W\d])\w+|[^\W\d]\w*)
  | (?P<num>\d(?:[\w]|\.(?=\d))*)
  | (?P<punct>.)
    """,
    re.VERBOSE | re.DOTALL,
)


def _unescape(body: str) -> str:
    if "\\" not in body:
        return body
    out, i, n = [], 0, len(body)
    while i < n:
        ch = body[i]
        if ch == "\\" and i + 1 < n:
            nxt = body[i + 1]
            if nxt == "\n":  # line continuation: skip the newline and indent
                i += 2
                while i < n and body[i] in " \t\r\n":
                    i += 1
                continue
            out.append(_ESC.get(nxt, "\\" + nxt))
            i += 2
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def lex(text: str) -> list[Tok]:
    toks: list[Tok] = []
    pos, n = 0, len(text)
    match = _TOKEN_RE.match
    while pos < n:
        m = match(text, pos)
        kind = m.lastgroup
        if kind == "hashes":
            kind = "raw"
        if kind in ("ws", "line"):
            pos = m.end()
        elif kind == "block":
            depth, i = 1, m.end()
            while depth:
                a, b = text.find("/*", i), text.find("*/", i)
                if b < 0:
                    raise LexError("unterminated block comment")
                if 0 <= a < b:
                    depth, i = depth + 1, a + 2
                else:
                    depth, i = depth - 1, b + 2
            pos = i
        elif kind == "raw":
            hashes = m.group("hashes")
            end = text.find('"' + hashes, m.end())
            if end < 0:
                raise LexError("unterminated raw string")
            toks.append(Tok("str", text[m.end():end]))
            pos = end + 1 + len(hashes)
        elif kind == "str":
            body = m.group(0)
            body = body[body.index('"') + 1:-1]
            toks.append(Tok("str", _unescape(body)))
            pos = m.end()
        elif kind in ("char", "life", "num"):
            toks.append(Tok("lit", m.group(0)))
            pos = m.end()
        elif kind == "ident":
            word = m.group(0)
            toks.append(Tok("ident", word[2:] if word.startswith("r#") else word))
            pos = m.end()
        else:
            ch = m.group(0)
            if ch == '"':
                raise LexError("unterminated string")
            toks.append(Tok("punct", ch))
            pos = m.end()
    return toks


# ---------------------------------------------------------------------------
# cfg predicates
# ---------------------------------------------------------------------------

def parse_pred(toks: list[Tok], i: int):
    """Parses one cfg predicate starting at toks[i]; returns (tree, next_i)."""
    t = toks[i]
    if t.kind != "ident":
        raise ValueError("bad cfg predicate")
    name = t.value
    i += 1
    if i < len(toks) and toks[i].kind == "punct" and toks[i].value == "=":
        if toks[i + 1].kind != "str":
            raise ValueError("bad cfg value")
        return ("kv", name, toks[i + 1].value), i + 2
    if i < len(toks) and toks[i].kind == "punct" and toks[i].value == "(":
        i += 1
        args = []
        while not (toks[i].kind == "punct" and toks[i].value == ")"):
            if name in ("all", "any", "not"):
                arg, i = parse_pred(toks, i)
                args.append(arg)
            else:  # an unknown predicate function: skip its arguments
                depth = 0
                while depth or not (toks[i].kind == "punct" and toks[i].value in ",)"):
                    if toks[i].kind == "punct" and toks[i].value == "(":
                        depth += 1
                    elif toks[i].kind == "punct" and toks[i].value == ")":
                        depth -= 1
                    i += 1
                args.append(("unknown",))
            if toks[i].kind == "punct" and toks[i].value == ",":
                i += 1
        i += 1
        if name == "not" and len(args) != 1:
            raise ValueError("not() takes one predicate")
        if name in ("all", "any", "not"):
            return (name, args), i
        return ("unknown",), i
    return ("word", name), i


def eval_pred(tree, target: dict, features: set[str] | None) -> str:
    kind = tree[0]
    if kind == "all":
        return t_and(eval_pred(a, target, features) for a in tree[1])
    if kind == "any":
        return t_or(eval_pred(a, target, features) for a in tree[1])
    if kind == "not":
        return t_not(eval_pred(tree[1][0], target, features))
    if kind == "word":
        name = tree[1]
        if name == "unix":
            return T if target["target_family"] == "unix" else F
        if name == "windows":
            return T if target["target_family"] == "windows" else F
        if name == "true":
            return T
        if name == "false":
            return F
        if name in FALSE_CFGS:
            return F
        return M
    if kind == "kv":
        key, value = tree[1], tree[2]
        if key == "feature":
            # `features` is the union over every build (cargo metadata unifies
            # targets, dependency kinds and feature sets). A feature outside it
            # is off in every build; one inside it may still be off in a given
            # build (resolver 2 resolves per target and per dependency kind),
            # so it is only "maybe": `not(feature = "x")` must not count as
            # false just because some build enables x.
            if features is None or value in features:
                return M
            return F
        if key == "target_family" and value == "wasm":
            return F
        if key in target:
            return T if target[key] == value else F
        return M
    return M


def dead_for_all_targets(conds, features) -> bool:
    """True when the AND of `conds` is false for every target."""
    if not conds:
        return False
    for target in TARGETS.values():
        if t_and(eval_pred(c, target, features) for c in conds) != F:
            return False
    return True


# ---------------------------------------------------------------------------
# Rust source scan
# ---------------------------------------------------------------------------

class Unresolvable(Exception):
    """A construct the scan cannot follow safely: the crate is not pruned."""


@dataclass
class ModDecl:
    name: str
    path: str | None      # #[path = ".."] value, or the include!() path
    conds: list           # cfg predicates that all must hold
    inline: list          # enclosing inline module dir components
    include: bool = False  # an `include!("..")` of Rust source, not a `mod`
    alt_paths: list = field(default_factory=list)  # (pred, path) from cfg_attr


@dataclass
class FileScan:
    decls: list = field(default_factory=list)
    strings: list = field(default_factory=list)
    file_conds: list = field(default_factory=list)
    macro_mod: bool = False  # a `mod $name` that a macro expands


def _split_top(toks: list[Tok]) -> list[list[Tok]]:
    """Splits tokens on commas outside brackets."""
    parts, cur, depth = [], [], 0
    for t in toks:
        if t.kind == "punct" and t.value in "([{":
            depth += 1
        elif t.kind == "punct" and t.value in ")]}":
            depth -= 1
        if depth == 0 and t.kind == "punct" and t.value == ",":
            parts.append(cur)
            cur = []
        else:
            cur.append(t)
    if cur:
        parts.append(cur)
    return parts


def parse_attr(toks: list[Tok]):
    """toks: the tokens between `#[` and `]`.

    Returns a list of (kind, payload, path_token): ("cfg", pred, None),
    ("path", value, tok), ("cfgpath", (pred, value), tok) or ("other", None, None).
    """
    if not toks or toks[0].kind != "ident":
        return [("other", None, None)]
    head = toks[0].value
    if head == "cfg" and len(toks) >= 3 and toks[1].value == "(":
        try:
            pred, _ = parse_pred(toks, 2)
        except (ValueError, IndexError):
            pred = ("unknown",)  # e.g. `#[cfg($meta)]` in a macro: maybe true
        return [("cfg", pred, None)]
    if head == "path":
        if len(toks) == 3 and toks[1].value == "=" and toks[2].kind == "str":
            return [("path", toks[2].value, toks[2])]
        raise Unresolvable("#[path] with a non-literal value")
    if head == "cfg_attr" and len(toks) >= 3 and toks[1].value == "(" and toks[-1].value == ")":
        parts = _split_top(toks[2:-1])
        if len(parts) < 2:
            return [("other", None, None)]
        try:
            pred, used = parse_pred(parts[0], 0)
            if used != len(parts[0]):
                raise ValueError("trailing tokens in cfg_attr predicate")
        except (ValueError, IndexError):
            pred = ("unknown",)
        out = []
        for sub in parts[1:]:
            if sub and sub[0].kind == "ident" and sub[0].value == "path":
                if len(sub) == 3 and sub[1].value == "=" and sub[2].kind == "str":
                    out.append(("cfgpath", (pred, sub[2].value), sub[2]))
                else:
                    raise Unresolvable("cfg_attr(.., path) with a non-literal value")
            elif sub and sub[0].kind == "ident" and sub[0].value == "cfg_attr" and any(
                    t.kind == "ident" and t.value == "path" for t in sub):
                raise Unresolvable("nested cfg_attr with a path")
            elif sub and sub[0].kind == "ident" and sub[0].value == "cfg":
                out.append(("other", None, None))  # cfg inside cfg_attr: rare, maybe true
        return out or [("other", None, None)]
    return [("other", None, None)]


def scan_rust(text: str) -> FileScan:
    toks = lex(text)
    out = FileScan()
    consumed: set[int] = set()  # string tokens that are module paths, not data
    out.macro_mod = any(
        a.kind == "ident" and a.value == "mod" and b.kind == "punct" and b.value == "$"
        for a, b in zip(toks, toks[1:])
    )
    # Frames: one per `{`. kind: "mod" (inline module), "cfgif", "other".
    frames: list[dict] = []
    pending_attrs: list = []
    pending_chain: list | None = None  # conds of a closed cfg_if branch chain
    items_seen_top = False
    i, n = 0, len(toks)

    def collect_attr(j):
        # toks[j] is "[" ; returns (attr_tokens, index after "]")
        depth, k = 0, j
        while k < n:
            if toks[k].kind == "punct" and toks[k].value == "[":
                depth += 1
            elif toks[k].kind == "punct" and toks[k].value == "]":
                depth -= 1
                if depth == 0:
                    return toks[j + 1:k], k + 1
            k += 1
        raise LexError("unterminated attribute")

    def current_conds():
        conds = list(out.file_conds)
        for fr in frames:
            conds.extend(fr["conds"])
        return conds

    def inline_dirs():
        return [fr["dir"] for fr in frames if fr["kind"] == "mod"]

    while i < n:
        t = toks[i]
        # Inner attribute: #![...]
        if t.kind == "punct" and t.value == "#" and i + 2 < n and toks[i + 1].value == "!" and toks[i + 2].value == "[":
            attr, i = collect_attr(i + 2)
            for kind, payload, _ in parse_attr(attr):
                if kind == "cfg":
                    if not frames and not items_seen_top:
                        out.file_conds.append(payload)
                    elif frames and frames[-1]["kind"] == "mod" and not frames[-1]["items_seen"]:
                        frames[-1]["conds"].append(payload)
            continue
        # Outer attribute: #[...]
        if t.kind == "punct" and t.value == "#" and i + 1 < n and toks[i + 1].value == "[":
            attr, i = collect_attr(i + 1)
            pending_attrs.extend(parse_attr(attr))
            continue
        # cfg_if-style branch: `if #[cfg(..)] {` / `else if #[cfg(..)] {` / `else {`
        if t.kind == "ident" and t.value == "if" and i + 2 < n and toks[i + 1].value == "#" and toks[i + 2].value == "[":
            attr, j = collect_attr(i + 2)
            parsed = parse_attr(attr)
            kind, payload = parsed[0][0], parsed[0][1]
            if kind == "cfg" and j < n and toks[j].value == "{":
                chain = pending_chain if (i > 0 and toks[i - 1].kind == "ident" and toks[i - 1].value == "else" and pending_chain is not None) else []
                frames.append({"kind": "cfgif", "conds": [payload], "chain": chain + [payload], "items_seen": True})
                pending_chain = None
                pending_attrs = []
                i = j + 1
                continue
        if t.kind == "ident" and t.value == "else" and pending_chain is not None and i + 1 < n and toks[i + 1].value == "{":
            prev = pending_chain
            frames.append({"kind": "cfgif", "conds": [("not", [("any", prev)])], "chain": None, "items_seen": True})
            pending_chain = None
            pending_attrs = []
            i += 2
            continue
        if not (t.kind == "ident" and t.value == "else"):
            pending_chain = None if not (t.kind == "ident" and t.value == "if") else pending_chain
        # include!("file.rs"): the included file's items are part of this
        # module, and its `mod` declarations resolve from its own directory.
        if (t.kind == "ident" and t.value == "include" and i + 2 < n
                and toks[i + 1].value == "!" and toks[i + 2].value in "(["):
            close = ")" if toks[i + 2].value == "(" else "]"
            if i + 4 < n and toks[i + 3].kind == "str" and toks[i + 4].value == close:
                conds = current_conds() + [p for k, p, _ in pending_attrs if k == "cfg"]
                out.decls.append(ModDecl(toks[i + 3].value, toks[i + 3].value, conds, inline_dirs(), include=True))
                consumed.add(id(toks[i + 3]))
            else:
                k, depth = i + 2, 0
                arg = []
                while k < n:
                    if toks[k].value in "([{":
                        depth += 1
                    elif toks[k].value in ")]}":
                        depth -= 1
                        if depth == 0:
                            break
                    arg.append(toks[k])
                    k += 1
                if not any(a.kind == "str" and a.value == "OUT_DIR" for a in arg):
                    raise Unresolvable("include! with a computed path")
            pending_attrs = []
            i += 3
            continue
        # Visibility before `mod`
        j = i
        if t.kind == "ident" and t.value == "pub":
            j = i + 1
            if j < n and toks[j].value == "(":
                depth = 0
                while j < n:
                    if toks[j].value == "(":
                        depth += 1
                    elif toks[j].value == ")":
                        depth -= 1
                        if depth == 0:
                            j += 1
                            break
                    j += 1
        if j < n and toks[j].kind == "ident" and toks[j].value == "mod" and j + 1 < n and toks[j + 1].kind == "ident":
            name = toks[j + 1].value
            nxt = toks[j + 2] if j + 2 < n else None
            conds = current_conds() + [p for k, p, _ in pending_attrs if k == "cfg"]
            paths = [p for k, p, _ in pending_attrs if k == "path"]
            path = paths[-1] if paths else None
            alts = [p for k, p, _ in pending_attrs if k == "cfgpath"]
            for k, _, tok in pending_attrs:
                if tok is not None:
                    consumed.add(id(tok))
            if nxt is not None and nxt.value == ";":
                out.decls.append(ModDecl(name, path, conds, inline_dirs(), alt_paths=alts))
                pending_attrs = []
                items_seen_top = True
                if frames:
                    frames[-1]["items_seen"] = True
                i = j + 3
                continue
            if nxt is not None and nxt.value == "{":
                if alts:
                    raise Unresolvable("cfg_attr path on an inline module")
                frames.append({"kind": "mod", "conds": [p for k, p, _ in pending_attrs if k == "cfg"],
                               "dir": path if path is not None else name, "items_seen": False})
                pending_attrs = []
                items_seen_top = True
                i = j + 3
                continue
        if t.kind == "punct" and t.value == "{":
            frames.append({"kind": "other", "conds": [], "items_seen": True})
            pending_attrs = []
        elif t.kind == "punct" and t.value == "}":
            if not frames:
                raise LexError("unbalanced }")
            fr = frames.pop()
            pending_chain = fr.get("chain") if fr["kind"] == "cfgif" else None
            pending_attrs = []
        elif t.kind == "punct" and t.value == ";":
            pending_attrs = []
        else:
            if not (t.kind == "ident" and t.value == "pub"):
                items_seen_top = True
                if frames:
                    frames[-1]["items_seen"] = True
        i += 1
    if frames:
        raise LexError("unbalanced {")
    out.strings = [t.value for t in toks if t.kind == "str" and id(t) not in consumed]
    return out


# ---------------------------------------------------------------------------
# In-file transformation: dead items, comments, docs, whitespace
# ---------------------------------------------------------------------------

# Comments that carry a copyright, license or attribution notice are kept:
# Apache-2.0 section 4(c) requires keeping such notices in redistributed
# source files, and CRAN asks for the authorship of every vendored crate.
NOTICE_RE = re.compile(
    r"copyright|licen[cs]e|spdx|\(c\)|©|all rights reserved|permission is hereby granted"
    r"|warrant|patent|trademark|attribution|author",
    re.I,
)
# Apache-2.0 section 4(b): modified files carry a prominent notice.
MARKER = ("// Modified by rattlerthis (tools/vendor-minimize.py) for vendoring: "
          "comments, documentation and test code removed.")

# Proc macros that read `doc` attributes (displaydoc turns doc comments into
# Display impls). A crate that depends on one keeps its doc comments.
DOC_READING_MACROS = {"displaydoc", "extendr-macros", "strum", "strum_macros",
                      "windows-interface", "zerocopy", "zerocopy-derive"}


@dataclass
class STok:
    kind: str   # ws, comment, doc, idoc, str, lit, ident, punct
    text: str   # source text of the token
    start: int
    end: int
    value: str = ""


def lex_spans(text: str) -> list[STok]:
    """Like lex(), but keeps whitespace and comments, with source spans."""
    toks: list[STok] = []
    pos, n = 0, len(text)
    match = _TOKEN_RE.match
    while pos < n:
        m = match(text, pos)
        kind = m.lastgroup
        if kind == "hashes":
            kind = "raw"
        if kind == "block":
            depth, i = 1, m.end()
            while depth:
                a, b = text.find("/*", i), text.find("*/", i)
                if b < 0:
                    raise LexError("unterminated block comment")
                if 0 <= a < b:
                    depth, i = depth + 1, a + 2
                else:
                    depth, i = depth - 1, b + 2
            t = text[pos:i]
            if t.startswith("/*!"):
                k = "idoc"
            elif t.startswith("/**") and not t.startswith("/***") and t != "/**/":
                k = "doc"
            else:
                k = "comment"
            toks.append(STok(k, t, pos, i))
            pos = i
            continue
        if kind == "line":
            t = m.group(0)
            if t.startswith("//!"):
                k = "idoc"
            elif t.startswith("///") and not t.startswith("////"):
                k = "doc"
            else:
                k = "comment"
            toks.append(STok(k, t, pos, m.end()))
            pos = m.end()
            continue
        if kind == "raw":
            hashes = m.group("hashes")
            end = text.find('"' + hashes, m.end())
            if end < 0:
                raise LexError("unterminated raw string")
            end = end + 1 + len(hashes)
            toks.append(STok("str", text[pos:end], pos, end, text[m.end():end - 1 - len(hashes)]))
            pos = end
            continue
        t = m.group(0)
        if kind == "str":
            body = t[t.index('"') + 1:-1]
            toks.append(STok("str", t, pos, m.end(), _unescape(body)))
        elif kind == "ws":
            toks.append(STok("ws", t, pos, m.end()))
        elif kind in ("char", "life", "num"):
            toks.append(STok("lit", t, pos, m.end(), t))
        elif kind == "ident":
            toks.append(STok("ident", t, pos, m.end(), t[2:] if t.startswith("r#") else t))
        else:
            if t == '"':
                raise LexError("unterminated string")
            toks.append(STok("punct", t, pos, m.end(), t))
        pos = m.end()
    return toks


_OPEN = {"(": ")", "[": "]", "{": "}"}


def _match_close(sig, i):
    """sig[i] opens a bracket; returns the index of its closing bracket."""
    depth = 0
    for k in range(i, len(sig)):
        v = sig[k].value if sig[k].kind == "punct" else None
        if v in _OPEN:
            depth += 1
        elif v in (")", "]", "}"):
            depth -= 1
            if depth == 0:
                return k
            if depth < 0:
                return None
    return None


def _find_depth0(sig, i, targets):
    """First index >= i of a punct in `targets` outside brackets."""
    depth = 0
    for k in range(i, len(sig)):
        t = sig[k]
        if t.kind != "punct":
            continue
        if depth == 0 and t.value in targets:
            return k
        if t.value in _OPEN:
            depth += 1
        elif t.value in (")", "]", "}"):
            depth -= 1
            if depth < 0:
                return None
    return None


def _is(t, value, kind=None):
    return t is not None and t.value == value and (kind is None or t.kind == kind)


def item_end(sig, k):
    """Index of the last token of the item that starts at sig[k], or None."""
    n = len(sig)
    at = lambda i: sig[i] if i < n else None
    if _is(at(k), "pub", "ident"):
        k += 1
        if _is(at(k), "(", "punct"):
            c = _match_close(sig, k)
            if c is None:
                return None
            k = c + 1
    while True:
        t = at(k)
        if t is None:
            return None
        if t.kind == "ident" and t.value in ("unsafe", "async", "default", "safe"):
            k += 1
        elif t.kind == "ident" and t.value == "const" and at(k + 1) is not None and at(k + 1).value in ("fn", "unsafe", "async", "extern"):
            k += 1
        elif t.kind == "ident" and t.value == "extern" and at(k + 1) is not None and at(k + 1).kind == "str":
            k += 2 if at(k + 2) is not None and at(k + 2).value in ("fn", "{", "unsafe") else 0
            if at(k) is t:
                return None
            if _is(at(k), "{", "punct"):
                return _match_close(sig, k)
        else:
            break
    t = at(k)
    if t is None:
        return None
    kw = t.value if t.kind == "ident" else None
    if kw == "extern" and _is(at(k + 1), "crate", "ident"):
        return _find_depth0(sig, k, {";"})
    if kw == "extern" and _is(at(k + 1), "{", "punct"):
        return _match_close(sig, k + 1)
    if kw in ("use", "static", "const", "type"):
        return _find_depth0(sig, k, {";"})
    if kw in ("fn", "struct", "union", "enum", "impl", "trait", "mod"):
        e = _find_depth0(sig, k, {";", "{"})
        if e is None:
            return None
        return e if sig[e].value == ";" else _match_close(sig, e)
    if kw == "macro_rules" and _is(at(k + 1), "!", "punct"):
        g = k + 3
        if at(g) is None or at(g).value not in _OPEN:
            return None
        c = _match_close(sig, g)
        if c is None:
            return None
        if at(g).value == "{":
            return c + 1 if _is(at(c + 1), ";", "punct") else c
        return c + 1 if _is(at(c + 1), ";", "punct") else None
    # A macro invocation: path `!` group
    j = k
    while at(j) is not None and (at(j).kind == "ident" or at(j).value == ":"):
        j += 1
    if j > k and _is(at(j), "!", "punct") and at(j + 1) is not None and at(j + 1).value in _OPEN:
        c = _match_close(sig, j + 1)
        if c is None:
            return None
        if at(j + 1).value == "{":
            return c + 1 if _is(at(c + 1), ";", "punct") else c
        return c + 1 if _is(at(c + 1), ";", "punct") else None
    return None


def _attr_info(sig, a, b):
    """sig[a] is '#', sig[b] the closing ']'. Returns (kind, payload)."""
    inner = sig[a + 2:b] if sig[a + 1].value == "[" else sig[a + 3:b]
    if not inner:
        return ("other", None)
    head = inner[0]
    if head.kind == "ident" and head.value in ("test", "bench") and len(inner) == 1:
        return ("test", None)
    if head.kind == "ident" and head.value == "cfg" and len(inner) >= 3 and inner[1].value == "(":
        try:
            pred, _ = parse_pred([Tok(t.kind, t.value) for t in inner], 2)
        except (ValueError, IndexError):
            pred = ("unknown",)
        return ("cfg", pred)
    if head.kind == "ident" and head.value == "doc" and len(inner) >= 3 and inner[1].value == "=":
        rest = inner[2:]
        if len(rest) == 1 and rest[0].kind == "str":
            return ("doc", None)
        if (len(rest) == 5 and rest[0].value == "include_str" and rest[1].value == "!"
                and rest[2].value == "(" and rest[3].kind == "str" and rest[4].value == ")"):
            return ("doc", None)
    return ("other", None)


def transform_rust(text: str, features, strip_docs: bool) -> str:
    """The minimized source of one Rust file (unchanged text if nothing to do)."""
    toks = lex_spans(text)
    sig_idx = [i for i, t in enumerate(toks) if t.kind not in ("ws", "comment", "doc", "idoc")]
    sig = [toks[i] for i in sig_idx]
    remove: list[tuple[int, int]] = []  # character spans

    # Dead items and doc attributes. Item containers: the file, inline
    # `mod {}`, `impl {}`, `trait {}` and `extern {}` blocks. Function bodies,
    # macro definitions and other blocks are left alone.
    stack = ["items"]
    pending_container = False
    pending_fields = False
    at_item_start = True
    sig_ctx = ["other"] * len(sig)  # context of each code token
    i, n = 0, len(sig)
    while i < n:
        t = sig[i]
        ctx = stack[-1]
        sig_ctx[i] = ctx
        if t.kind == "punct" and t.value == "#" and i + 1 < n and sig[i + 1].value in ("[", "!"):
            # Attribute(s): an outer group is followed by an item.
            if sig[i + 1].value == "!":
                if i + 2 < n and sig[i + 2].value == "[":
                    c = _match_close(sig, i + 2)
                    if c is None:
                        raise LexError("unterminated attribute")
                    kind, _ = _attr_info(sig, i, c)
                    if strip_docs and kind == "doc" and ctx in ("items", "fields"):
                        remove.append((t.start, sig[c].end))
                    i = c + 1
                    continue
                i += 1
                continue
            j, attrs = i, []
            while j + 1 < n and sig[j].value == "#" and sig[j].kind == "punct" and sig[j + 1].value == "[":
                c = _match_close(sig, j + 1)
                if c is None:
                    raise LexError("unterminated attribute")
                attrs.append((j, c) + _attr_info(sig, j, c))
                j = c + 1
            if ctx == "items" and at_item_start:
                conds = [p for _, _, k, p in attrs if k == "cfg"]
                is_test = any(k == "test" for _, _, k, _ in attrs)
                if is_test or dead_for_all_targets(conds, features):
                    e = item_end(sig, j)
                    if e is not None:
                        # Take the outer doc comments right before the item too.
                        start_tok = sig_idx[i]
                        b = start_tok - 1
                        first = start_tok
                        while b >= 0 and toks[b].kind in ("ws", "doc"):
                            if toks[b].kind == "doc":
                                first = b
                            b -= 1
                        remove.append((toks[first].start, sig[e].end))
                        i = e + 1
                        at_item_start = True
                        pending_container = False
                        continue
            if strip_docs and ctx in ("items", "fields"):
                for a, c, k, _ in attrs:
                    if k == "doc":
                        remove.append((sig[a].start, sig[c].end))
            for q in range(i, j):
                sig_ctx[q] = ctx
            i = j
            continue
        if t.kind == "punct" and t.value == "{":
            if ctx == "items" and pending_container:
                stack.append("items")
            elif ctx == "items" and pending_fields:
                stack.append("fields")
            else:
                stack.append("other")
            pending_container = False
            pending_fields = False
            at_item_start = True
        elif t.kind == "punct" and t.value in ("(", "["):
            # Macro arguments, parameter lists, arrays: never item level.
            stack.append("other")
        elif t.kind == "punct" and t.value in (")", "]"):
            if len(stack) > 1:
                stack.pop()
        elif t.kind == "punct" and t.value == "}":
            if len(stack) > 1:
                stack.pop()
            at_item_start = True
            pending_container = False
            pending_fields = False
        elif t.kind == "punct" and t.value == ";":
            at_item_start = True
            pending_container = False
            pending_fields = False
        else:
            if ctx == "items" and t.kind == "ident":
                if at_item_start and t.value in ("mod", "impl", "trait", "extern"):
                    pending_container = True
                elif at_item_start and t.value in ("struct", "enum", "union"):
                    pending_container = False
                    pending_fields = True
                elif t.value in ("fn", "macro_rules", "struct", "enum", "union"):
                    pending_container = False
                    pending_fields = False
            if not (t.kind == "ident" and t.value in ("pub", "unsafe", "async", "default", "const", "extern", "crate", "in", "self", "super")) \
                    and not (t.kind == "punct" and t.value in "()") and not t.kind == "str":
                at_item_start = False
        i += 1

    # Comments: drop all but notices (a run of line comments is one group).
    # A doc comment goes only where no macro can see it: on an item or a
    # field (the context of the next code token is items or fields). Inside
    # a macro invocation, a `macro_rules!` matcher may require it (syn's
    # `define_punctuation!`, num-traits' `float_const_impl!`).
    next_ctx = ["other"] * (len(toks) + 1)
    pos_of = {ti: si for si, ti in enumerate(sig_idx)}
    nxt = "items"
    for ti in range(len(toks) - 1, -1, -1):
        if ti in pos_of:
            nxt = sig_ctx[pos_of[ti]]
        next_ctx[ti] = nxt
    k, m = 0, len(toks)
    while k < m:
        t = toks[k]
        if t.kind in ("comment", "doc", "idoc"):
            if t.kind != "comment" and not (strip_docs and next_ctx[k] in ("items", "fields")):
                k += 1
                continue
            group = [k]
            if t.text.startswith("//"):
                j = k + 1
                while j + 1 < m and toks[j].kind == "ws" and toks[j].text.count("\n") == 1 \
                        and toks[j + 1].kind == t.kind and toks[j + 1].text.startswith("//"):
                    group.append(j + 1)
                    j += 2
            text_all = " ".join(toks[g].text for g in group)
            if not (NOTICE_RE.search(text_all) or text_all.startswith(MARKER[:40])):
                for g in group:
                    remove.append((toks[g].start, toks[g].end))
            k = group[-1] + 1
            continue
        k += 1

    if remove:
        remove.sort()
        merged = []
        for a, b in remove:
            if merged and a <= merged[-1][1]:
                merged[-1] = (merged[-1][0], max(merged[-1][1], b))
            else:
                merged.append((a, b))
        remove = merged
    # Rebuild: removed spans become whitespace; whitespace runs collapse to
    # one newline (if they held one) or one space. Tokens are copied verbatim.
    out: list[str] = []
    pending = ""
    r = 0
    for t in toks:
        while r < len(remove) and remove[r][1] <= t.start:
            r += 1
        inside = r < len(remove) and remove[r][0] <= t.start and t.end <= remove[r][1]
        if inside or t.kind == "ws":
            ws = "\n" if (t.kind == "ws" and "\n" in t.text) else " "
            pending = "\n" if (pending == "\n" or ws == "\n") else " "
            continue
        if r < len(remove) and remove[r][0] < t.end and t.start < remove[r][1]:
            raise LexError("removal span cuts a token")
        if pending and out:
            out.append(pending)
        pending = ""
        out.append(t.text)
    result = "".join(out) + "\n" if out else ""
    # Self-check: the code tokens of the result are exactly those of the
    # input minus the removed spans (nothing fused, split or reordered).
    expected = []
    r = 0
    for t in sig:
        while r < len(remove) and remove[r][1] <= t.start:
            r += 1
        if not (r < len(remove) and remove[r][0] <= t.start and t.end <= remove[r][1]):
            expected.append((t.kind, t.text))
    got = [(t.kind, t.text) for t in lex_spans(result) if t.kind not in ("ws", "comment", "doc", "idoc")]
    if got != expected:
        raise LexError("rebuild check failed")
    if result == text:
        return text
    if text.startswith(MARKER):
        return result
    if result.startswith("#!") and not result.startswith("#!["):
        first, _, rest = result.partition("\n")
        return first + "\n" + MARKER + "\n" + rest
    return MARKER + "\n" + result


# ---------------------------------------------------------------------------
# Crates
# ---------------------------------------------------------------------------

LICENSE_RE = re.compile(r"(licen[cs]e|copying|copyright|notice|unlicense|authors|patents|credits)", re.I)

# Files that crates with a build script may lose: documentation and
# repository metadata that no build reads. Anything else in such a crate is
# kept, since a build script can read files we cannot see (directory scans).
DOC_EXTS = {".md", ".markdown", ".rst", ".adoc", ".png", ".jpg", ".jpeg", ".gif", ".svg", ".ico", ".pdf", ".html", ".htm", ".css"}
META_NAMES = {
    "Cargo.lock", "Cargo.toml.orig", ".cargo_vcs_info.json", ".gitignore", ".gitattributes",
    ".gitmodules", ".editorconfig", ".travis.yml", "appveyor.yml", ".appveyor.yml", "rustfmt.toml",
    ".rustfmt.toml", "clippy.toml", ".clippy.toml", "deny.toml", "release.toml", "codecov.yml",
    ".codecov.yml", "CODEOWNERS", ".mailmap", "flake.nix", "flake.lock", "shell.nix", "pixi.lock",
    ".pre-commit-config.yaml", "typos.toml", "_typos.toml", ".typos.toml", "triagebot.toml",
    "bors.toml", "Cross.toml", ".cirrus.yml", "renovate.json", ".envrc", "taplo.toml", ".taplo.toml",
}
ALWAYS_KEEP = {"Cargo.toml", ".cargo-checksum.json"}


def is_license(rel: str) -> bool:
    parts = rel.split("/")
    return any(LICENSE_RE.search(p) for p in parts)


@dataclass
class Crate:
    dir: str
    name: str
    version: str
    lib_root: str | None
    build_root: str | None
    build_sets_features: bool
    license_file: str | None


def read_crate(path: str) -> Crate:
    with open(os.path.join(path, "Cargo.toml"), "rb") as f:
        manifest = tomllib.load(f)
    pkg = manifest["package"]
    lib = manifest.get("lib", {})
    lib_root = lib.get("path", "src/lib.rs")
    if not os.path.isfile(os.path.join(path, lib_root)):
        lib_root = None
    build = pkg.get("build", True)
    if build is True or build is None:
        build_root = "build.rs" if os.path.isfile(os.path.join(path, "build.rs")) else None
    elif build is False:
        build_root = None
    else:
        build_root = build if os.path.isfile(os.path.join(path, build)) else None
    sets_features = False
    if build_root:
        bdir = os.path.dirname(os.path.join(path, build_root))
        for root, _, files in os.walk(bdir if build_root != "build.rs" else path):
            for fn in files:
                if fn.endswith(".rs") and (build_root == "build.rs" and root == path and fn == "build.rs" or build_root != "build.rs"):
                    with open(os.path.join(root, fn), encoding="utf-8", errors="replace") as f:
                        if "rustc-cfg=feature" in f.read():
                            sets_features = True
            if build_root == "build.rs":
                break
    return Crate(path, pkg["name"], str(pkg["version"]), lib_root, build_root, sets_features, pkg.get("license-file"))


def crate_files(path: str) -> list[str]:
    out = []
    for root, dirs, files in os.walk(path):
        dirs.sort()
        for fn in sorted(files):
            out.append(os.path.relpath(os.path.join(root, fn), path).replace(os.sep, "/"))
    return out


def norm(rel: str) -> str | None:
    parts = []
    for p in rel.replace("\\", "/").split("/"):
        if p in ("", "."):
            continue
        if p == "..":
            if not parts:
                return None
            parts.pop()
            continue
        parts.append(p)
    return "/".join(parts)


def winapi_closure(crate: Crate, features: set[str]) -> tuple[set[str], set[str]]:
    """The headers winapi's build script includes, and the libraries it links."""
    with open(os.path.join(crate.dir, "build.rs"), encoding="utf-8") as f:
        text = f.read()
    data = {}
    for m in re.finditer(r'\("([a-z0-9_]+)",\s*&\[([^\]]*)\],\s*&\[([^\]]*)\]\)', text):
        deps = re.findall(r'"([^"]+)"', m.group(2))
        libs = re.findall(r'"([^"]+)"', m.group(3))
        data[m.group(1)] = (deps, libs)
    if len(data) < 100 or "fn emit_libraries" not in text:
        raise Unresolvable("winapi build.rs not in the expected form")
    included = set(data) if "everything" in features else {h for h in features if h in data}
    todo = list(included)
    while todo:
        h = todo.pop()
        for dep in data[h][0]:
            if dep not in included:
                included.add(dep)
                todo.append(dep)
    libs = {lib for h in included for lib in data[h][1]}
    return included, libs


# ---------------------------------------------------------------------------
# Minimization
# ---------------------------------------------------------------------------

@dataclass
class Result:
    removed: dict = field(default_factory=dict)  # rel path -> (bytes, pass)
    notes: list = field(default_factory=list)


def module_pruning(crate: Crate, files: set[str], features: set[str] | None, res: Result,
                   scans: dict) -> set[str]:
    """Returns the .rs files that only cfg-dead module declarations load."""
    roots = [r for r in (crate.lib_root, crate.build_root) if r]
    if not roots:
        return set()

    def scan(rel):
        if rel not in scans:
            with open(os.path.join(crate.dir, rel), encoding="utf-8") as f:
                scans[rel] = scan_rust(f.read())
        return scans[rel]

    def resolve(rel, modrs, decl, path):
        """The file a declaration loads, with `path` as its #[path] (or None)."""
        base = os.path.dirname(rel)
        dirs = list(decl.inline)
        if path is not None and not dirs:
            c = norm(os.path.join(base, path))
            return [(c, True)] if c else []
        start = base if modrs else os.path.join(base, os.path.splitext(os.path.basename(rel))[0])
        if path is not None:
            c = norm(os.path.join(start, *dirs, path))
            return [(c, True)] if c else []
        a = norm(os.path.join(start, *dirs, decl.name + ".rs"))
        b = norm(os.path.join(start, *dirs, decl.name, "mod.rs"))
        return [(a, False), (b, True)]

    def child_targets(rel, modrs, decl):
        """[(file, loaded_as_mod_rs, extra_conds)] for one declaration."""
        if decl.include:
            c = norm(os.path.join(os.path.dirname(rel), decl.path))
            return [(c, True, [])] if c else []
        out = []
        # cfg_attr(pred, path = ..): that path when pred holds; the default
        # path (plain or #[path]) only where no such pred holds.
        for pred, p in decl.alt_paths:
            out += [(c, m, [pred]) for c, m in resolve(rel, modrs, decl, p)]
        default_cond = [("not", [("any", [p for p, _ in decl.alt_paths])])] if decl.alt_paths else []
        out += [(c, m, default_cond) for c, m in resolve(rel, modrs, decl, decl.path)]
        return out

    def walk(follow_dead: bool) -> set[str]:
        seen: dict[str, bool] = {}
        stack = [(r, True) for r in roots]
        while stack:
            rel, modrs = stack.pop()
            if rel in seen or rel not in files:
                continue
            seen[rel] = modrs
            sc = scan(rel)
            if not follow_dead and dead_for_all_targets(sc.file_conds, features):
                continue
            for d in sc.decls:
                for c, crs, extra in child_targets(rel, modrs, d):
                    if not follow_dead and dead_for_all_targets(d.conds + extra, features):
                        continue
                    if c in files:
                        stack.append((c, crs or os.path.basename(c) == "mod.rs"))
        return set(seen)

    try:
        live = walk(False)
        everything = walk(True)
        # A macro that expands to `mod $name;` declares modules a text scan
        # cannot resolve. Such a macro can only be used where it is compiled,
        # so the live files are checked; if one has it, the crate is kept whole.
        for rel in sorted(live):
            if scan(rel).macro_mod:
                raise Unresolvable(f"macro-declared module in {rel}")
    except (LexError, ValueError, IndexError, Unresolvable, UnicodeDecodeError) as e:
        res.notes.append(f"{os.path.basename(crate.dir)}: module pruning skipped ({e})")
        return set()
    return everything - live


def literal_protections(crate: Crate, files: set[str], survivors: set[str], scans: dict) -> set[str]:
    """Files named by a string literal in the crate's remaining Rust code."""
    by_base: dict[str, list[str]] = {}
    for f in files:
        by_base.setdefault(os.path.basename(f), []).append(f)
    prefixes = {}
    for f in files:
        parts = f.split("/")
        for k in range(1, len(parts)):
            prefixes.setdefault("/".join(parts[:k]), []).append(f)
    keep = set()
    for rel in sorted(survivors):
        if not rel.endswith(".rs"):
            continue
        if rel not in scans:
            try:
                with open(os.path.join(crate.dir, rel), encoding="utf-8") as fh:
                    scans[rel] = scan_rust(fh.read())
            except (LexError, ValueError, IndexError, Unresolvable, UnicodeDecodeError):
                try:
                    with open(os.path.join(crate.dir, rel), encoding="utf-8") as fh:
                        scans[rel] = FileScan(strings=[t.value for t in lex(fh.read()) if t.kind == "str"])
                except (LexError, UnicodeDecodeError):
                    return set(files)  # cannot read the literals: protect everything
        base = os.path.dirname(rel)
        # Only a build script can read a whole directory (a directory scan);
        # library code reads files through include!/include_str!/include_bytes!.
        in_build = crate.build_root is not None and (
            rel == crate.build_root
            or (os.path.dirname(crate.build_root) and rel.startswith(os.path.dirname(crate.build_root) + "/"))
        )
        for s in scans[rel].strings:
            if not s or len(s) > 300 or "\n" in s:
                continue
            for cand in {norm(os.path.join(base, s)), norm(s), norm(s.lstrip("/"))}:
                if not cand:
                    continue
                if cand in files:
                    keep.add(cand)
                if in_build and cand in prefixes:
                    keep.update(prefixes[cand])
            # A bare file name (no directory part) may be joined to a path at
            # run time: keep every file of that name.
            if "/" not in s and "\\" not in s and s in by_base:
                keep.update(by_base[s])
    return keep


def reads_docs(crate: Crate) -> bool:
    """Whether the crate depends on a proc macro that reads doc comments."""
    with open(os.path.join(crate.dir, "Cargo.toml"), "rb") as f:
        manifest = tomllib.load(f)
    tables = [manifest.get(k, {}) for k in ("dependencies", "build-dependencies")]
    for tgt in manifest.get("target", {}).values():
        tables += [tgt.get(k, {}) for k in ("dependencies", "build-dependencies")]
    for table in tables:
        for name, spec in table.items():
            pkg = spec.get("package", name) if isinstance(spec, dict) else name
            if name in DOC_READING_MACROS or pkg in DOC_READING_MACROS:
                return True
    return False


def minimize_crate(crate: Crate, features: set[str] | None, res: Result):
    files = set(crate_files(crate.dir))
    feats = features
    if crate.build_sets_features and crate.name != "winapi":
        feats = None  # the build script may turn on features cargo did not
    winapi_libs = None
    if crate.name == "winapi" and features is not None:
        try:
            included, winapi_libs = winapi_closure(crate, features)
            feats = included | features
        except Unresolvable as e:
            feats = None
            res.notes.append(f"winapi: {e}")
    delete: dict[str, str] = {}
    scans: dict[str, FileScan] = {}

    for rel in module_pruning(crate, files, feats, res, scans):
        delete[rel] = "rust-modules"

    # Literal protections are computed from what survives; a protection can
    # only shrink the deletion set, so iterate to a fixed point.
    while True:
        survivors = files - set(delete)
        protected = literal_protections(crate, files, survivors, scans)
        back = [r for r in delete if r in protected]
        if not back:
            break
        for r in back:
            del delete[r]

    # In-file pass on the remaining Rust sources that no string literal names
    # (a file named by a literal may be read as data, so it stays verbatim).
    # Removing code can only remove literals, so the protected set only
    # shrinks: repeat until no further file can be edited (a fixed point,
    # which is what makes a second run a no-op).
    strip_docs = not reads_docs(crate)
    modified: dict[str, bytes] = {}
    tried: set[str] = set()
    while True:
        changed = False
        for rel in sorted(files - set(delete)):
            if not rel.endswith(".rs") or rel in protected or rel in tried:
                continue
            tried.add(rel)
            path = os.path.join(crate.dir, rel)
            with open(path, "rb") as fh:
                raw = fh.read()
            try:
                text = raw.decode("utf-8")
                new = transform_rust(text, feats, strip_docs)
            except (UnicodeDecodeError, LexError, ValueError, IndexError) as e:
                res.notes.append(f"{os.path.basename(crate.dir)}/{rel}: left as is ({e})")
                continue
            if new != text:
                modified[rel] = new.encode("utf-8")
                data = new
                try:
                    scans[rel] = scan_rust(data)
                except (LexError, ValueError, IndexError, Unresolvable):
                    scans[rel] = FileScan(strings=[t.value for t in lex(data) if t.kind == "str"])
                changed = True
        if not changed:
            break
        # Literals in removed code (test fixtures) no longer protect anything.
        protected = literal_protections(crate, files, files - set(delete), scans)
        for rel in [r for r in delete if r in protected]:
            del delete[rel]

    for rel in sorted(files - set(delete)):
        base = os.path.basename(rel)
        if rel.endswith(".rs") or base in ALWAYS_KEEP or rel in protected:
            continue
        if is_license(rel) or rel == crate.license_file:
            continue
        if crate.build_root:
            ext = os.path.splitext(base)[1].lower()
            if ext in DOC_EXTS or base in META_NAMES or rel.startswith(".github/"):
                delete[rel] = "non-source"
            continue
        delete[rel] = "non-source"

    return delete, winapi_libs, modified


def apply(crate_dir: str, delete: dict[str, str], res: Result, check_only: bool,
          modified: dict[str, bytes] | None = None):
    modified = modified or {}
    for rel in sorted(modified):
        p = os.path.join(crate_dir, rel)
        saved = os.path.getsize(p) - len(modified[rel])
        res.removed[os.path.join(os.path.basename(crate_dir), rel)] = (saved, "rust-in-file")
        if not check_only:
            with open(p, "wb") as fh:
                fh.write(modified[rel])
    for rel in sorted(delete):
        p = os.path.join(crate_dir, rel)
        size = os.lstat(p).st_size
        res.removed[os.path.join(os.path.basename(crate_dir), rel)] = (size, delete[rel])
        if not check_only:
            os.remove(p)
    if check_only or not (delete or modified):
        return
    # Drop now-empty directories, then the deleted files' checksum entries.
    for root, dirs, files in os.walk(crate_dir, topdown=False):
        if root != crate_dir and not os.listdir(root):
            os.rmdir(root)
    ck = os.path.join(crate_dir, ".cargo-checksum.json")
    with open(ck, encoding="utf-8") as f:
        data = json.load(f)
    data["files"] = {k: v for k, v in data["files"].items() if os.path.lexists(os.path.join(crate_dir, k))}
    for rel, content in modified.items():
        data["files"][rel] = hashlib.sha256(content).hexdigest()
    with open(ck, "w", encoding="utf-8") as f:
        json.dump(data, f, separators=(",", ":"), sort_keys=True)


def verify_checksums(crate_dir: str) -> list[str]:
    with open(os.path.join(crate_dir, ".cargo-checksum.json"), encoding="utf-8") as f:
        data = json.load(f)
    bad = []
    for rel, digest in data["files"].items():
        p = os.path.join(crate_dir, rel)
        if not os.path.isfile(p):
            bad.append(f"{rel}: listed but missing")
            continue
        with open(p, "rb") as fh:
            if hashlib.sha256(fh.read()).hexdigest() != digest:
                bad.append(f"{rel}: checksum mismatch")
    return bad


def load_features(metadata_path: str) -> dict[tuple[str, str], set[str]]:
    with open(metadata_path, encoding="utf-8") as f:
        meta = json.load(f)
    pkgs = {p["id"]: (p["name"], p["version"]) for p in meta["packages"]}
    out: dict[tuple[str, str], set[str]] = {}
    for node in meta["resolve"]["nodes"]:
        key = pkgs[node["id"]]
        out.setdefault(key, set()).update(node.get("features", []))
    return out


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("vendor_dir")
    ap.add_argument("--metadata", required=True, help="cargo metadata --all-features JSON")
    ap.add_argument("--check", action="store_true", help="delete nothing; exit 1 if anything would be deleted")
    ap.add_argument("--report", help="write a TSV of the deleted files (crate/path, bytes, pass)")
    args = ap.parse_args(argv)

    features = load_features(args.metadata)
    res = Result()
    crates = sorted(d for d in os.listdir(args.vendor_dir) if os.path.isfile(os.path.join(args.vendor_dir, d, "Cargo.toml")))
    for name in crates:
        crate = read_crate(os.path.join(args.vendor_dir, name))
        feats = features.get((crate.name, crate.version))
        if feats is None:
            res.notes.append(f"{name}: not in cargo metadata; features unknown")
        delete, winapi_libs, modified = minimize_crate(crate, feats, res)
        apply(crate.dir, delete, res, args.check, modified)
        if winapi_libs is not None:
            libs_crate = os.path.join(args.vendor_dir, "winapi-x86_64-pc-windows-gnu")
            if os.path.isdir(os.path.join(libs_crate, "lib")):
                have = set(os.listdir(os.path.join(libs_crate, "lib")))
                need = {f"libwinapi_{lib}.a" for lib in winapi_libs}
                missing = sorted(need - have)
                if missing:
                    print("error: winapi needs import libraries that are missing:", *missing, file=sys.stderr)
                    return 2
                drop = {f"lib/{f}": "winapi-import-libs" for f in sorted(have - need) if f.startswith("libwinapi_") and f.endswith(".a")}
                apply(libs_crate, drop, res, args.check)
                res.notes.append(f"winapi: {len(need)} import libraries kept: {', '.join(sorted(winapi_libs))}")

    # Every crate must still pass cargo's checksum verification.
    if not args.check:
        problems = []
        for name in crates:
            problems += [f"{name}/{p}" for p in verify_checksums(os.path.join(args.vendor_dir, name))]
        if problems:
            print("error: checksum verification failed:", *problems[:20], sep="\n  ", file=sys.stderr)
            return 2

    by_pass: dict[str, list] = {}
    for rel, (size, why) in res.removed.items():
        by_pass.setdefault(why, []).append(size)
    total = sum(s for s, _ in res.removed.values())
    verb = "would remove" if args.check else "removed"
    print(f"vendor-minimize: {verb} {total / 1e6:.1f}MB ({len(res.removed)} files deleted or edited) in {len(crates)} crates")
    for why in sorted(by_pass):
        print(f"  {why:20s} {len(by_pass[why]):6d} files {sum(by_pass[why]) / 1e6:8.1f}MB")
    for note in res.notes:
        print("  note:", note)
    if args.report:
        with open(args.report, "w", encoding="utf-8") as f:
            f.write("path\tbytes\tpass\n")
            for rel in sorted(res.removed):
                size, why = res.removed[rel]
                f.write(f"{rel}\t{size}\t{why}\n")
    if args.check and res.removed:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

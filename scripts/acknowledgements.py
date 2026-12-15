#!/usr/bin/env python3
"""Writes Sources/NightPdf/Acknowledgements.txt: every crate linked into the app (Sources/NightPdfCore/nightpdf-core
and its normal dependencies on the Apple targets; proc-macros run at build time only), with its
licence, its source, and the text of the licence it is used under, from Cargo's metadata and the
licence files each crate ships.

    python3 scripts/acknowledgements.py > Sources/NightPdf/Acknowledgements.txt

Run it again whenever Sources/NightPdfCore/Cargo.lock changes.
"""

import json
import os
import re
import subprocess
import sys

RUST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Sources", "NightPdfCore")
TARGETS = ["aarch64-apple-darwin", "x86_64-apple-darwin", "aarch64-apple-ios", "aarch64-apple-ios-sim"]
# Of a crate's "A OR B" licences, the first of these it offers is the one it is used under.
PREFERRED = ["MIT", "BSD-3-Clause", "Zlib", "Apache-2.0", "Unicode-3.0", "MPL-2.0"]
# Licence files named for one licence; other files (LICENSE, COPYING, COPYRIGHT, ...) always count.
FILE_LICENCE = [
    ("0BSD", "0BSD"),
    ("LLVM", "Apache-2.0 WITH LLVM-exception"),
    ("APACHE", "Apache-2.0"),
    ("MIT", "MIT"),
    ("ZLIB", "Zlib"),
    ("GPL", "GPL-2.0-only"),
    ("UNLICENSE", "Unlicense"),
    ("BSD-3", "BSD-3-Clause"),
]
LICENCE_URLS = {"MPL-2.0": "https://mozilla.org/MPL/2.0/"}


def run(*args):
    return subprocess.run(args, cwd=RUST, check=True, capture_output=True, text=True).stdout


def linked():
    """(name, version) of every crate the app links, but nightpdf-core itself."""
    targets = [arg for t in TARGETS for arg in ("--target", t)]
    out = run("cargo", "tree", "--locked", "-p", "nightpdf-core", "-e", "normal,no-proc-macro", *targets,
              "--prefix", "none", "--format", "{p}")
    crates = set()
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0] != "nightpdf-core":
            crates.add((parts[0], parts[1].lstrip("v")))
    return crates


def chosen(expression):
    """The licence a crate is used under, from its SPDX expression."""
    expression = expression.replace("/", " OR ")
    if " AND " in expression:
        return expression
    offered = [part.strip() for part in expression.split(" OR ")]
    for licence in PREFERRED:
        if licence in offered:
            return licence
    return offered[0]


def licence_files(directory, licence):
    """The crate's licence files that apply to `licence`."""
    files = []
    for name in sorted(os.listdir(directory)):
        if not re.match(r"(?i)(licen[cs]e|copying|copyright|notice|unlicense)", name):
            continue
        upper = name.upper()
        named = next((spdx for key, spdx in FILE_LICENCE if key in upper), None)
        if named is None or named in licence:
            files.append(os.path.join(directory, name))
    return files


def main():
    metadata = json.loads(run("cargo", "metadata", "--format-version", "1", "--locked"))
    crates = linked()
    packages = sorted(
        (p for p in metadata["packages"] if (p["name"], p["version"]) in crates),
        key=lambda p: (p["name"], p["version"]),
    )
    missing = crates - {(p["name"], p["version"]) for p in packages}
    if missing:
        sys.exit(f"no metadata for {sorted(missing)}")

    texts = {}  # licence text -> crates it applies to
    without_files = []
    lines = [
        "NightPdf includes the following open-source software, unmodified unless marked \"changed\":",
        "the changes are in Sources/NightPdfCore/vendor/<name>.patch of NightPdf's source.",
        "",
    ]
    for p in packages:
        licence = chosen(p["license"] or "")
        source = p.get("repository") or f"https://crates.io/crates/{p['name']}"
        used = "" if licence == p["license"] else f", used under {licence}"
        changed = " (changed)" if p["source"] is None else ""
        lines.append(f"{p['name']} {p['version']}{changed}: {p['license']}{used}. Source: {source}")
        files = licence_files(os.path.dirname(p["manifest_path"]), licence)
        if not files:
            without_files.append((p, licence))
        for path in files:
            with open(path, encoding="utf-8", errors="replace") as f:
                text = "\n".join(line.rstrip() for line in f.read().strip().splitlines())
            texts.setdefault(text, []).append(f"{p['name']} {p['version']}")

    lines.append("")
    for p, licence in without_files:
        url = LICENCE_URLS.get(licence, f"https://spdx.org/licenses/{licence}.html")
        lines.append(f"{p['name']} {p['version']} ships no licence file. Its licence, {licence}: {url}")
    for text, users in texts.items():
        lines += ["", "=" * 78, "Applies to: " + ", ".join(users), "=" * 78, "", text]
    print("\n".join(lines))


if __name__ == "__main__":
    main()

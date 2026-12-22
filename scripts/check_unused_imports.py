#!/usr/bin/env python3
"""Report imported names that a Mojo file never uses.

A name counts as used if it appears anywhere in the file outside its own import
statement, ignoring `#` comments and plain triple-quoted strings (docstrings).
So a name that is only mentioned in documentation is reported as unused.

Some imports look unused but are not, because `prism` uses `__extension` blocks
and an import is what brings an extension's conformances and methods into scope:
- A name that some `__extension` in `prism/` extends (`Int`, `String`, `SIMD`, ...)
  is never reported, e.g. `from prism import SIMD, String`.
- If every name a file imports from a module that declares `__extension` blocks
  is unused, none of them is reported: the import may be what keeps the
  module's extensions in scope (e.g. `from prism.bind import BindIndex` gives
  `Int` and `String` their `.bind_idx()`). Unused names next to a used one are
  still reported, since the used one keeps the module imported.

`__init__.mojo` files are skipped, because their imports are re-exports. To keep
any other import on purpose, end its line with `# keep-import`.

Usage:
    pixi run check_imports
    python3 utils/check_unused_imports.py [PATH ...]   # files or directories

Exits 1 if any unused import is found.
"""

from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_PATHS = ["prism", "test", "examples"]
IDENT = r"[A-Za-z_][A-Za-z0-9_]*"
KEEP_MARKER = "# keep-import"


@dataclass
class Import:
    line: int  # 1-based line of the statement's first line
    module: str  # The module imported from, or the module itself for `import x`.
    name: str  # The name the import binds in this file.
    start: int  # 0-based first line of the statement
    end: int  # 0-based last line of the statement
    keep: bool  # The statement carries the keep marker.


def strip_code(src: str) -> str:
    """Blank out comments and docstrings, keeping line numbers intact."""
    out = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if src.startswith('"""', i) or src.startswith("'''", i):
            q = src[i : i + 3]
            j = src.find(q, i + 3)
            j = n if j == -1 else j + 3
            # A prefixed string (t"""...""") can hold code in its `{}` fields, so keep it.
            if i > 0 and src[i - 1].isalpha():
                out.append(src[i:j])
            else:
                out.append("\n" * src.count("\n", i, j))
            i = j
            continue
        if c in "\"'":
            # Keep single-line strings (they may be t-strings), but skip past them so a `#` inside isn't a comment.
            j = i + 1
            while j < n and src[j] != c and src[j] != "\n":
                j += 2 if src[j] == "\\" else 1
            out.append(src[i : j + 1])
            i = j + 1
            continue
        if c == "#":
            j = src.find("\n", i)
            i = n if j == -1 else j
            continue
        out.append(c)
        i += 1
    return "".join(out)


def parse_imports(raw_lines: list[str], code_lines: list[str]) -> list[Import]:
    imports = []
    i = 0
    while i < len(code_lines):
        line = code_lines[i]
        m = re.match(r"^\s*from\s+([.\w]+)\s+import\s+(.*)$", line)
        if m:
            start, module, body = i, m.group(1), m.group(2)
            if body.lstrip().startswith("("):
                while ")" not in body:
                    i += 1
                    body += "\n" + code_lines[i]
                body = body[body.index("(") + 1 : body.index(")")]
            else:
                while body.rstrip().endswith("\\"):
                    i += 1
                    body = body.rstrip()[:-1] + code_lines[i]
            keep = any(KEEP_MARKER in raw_lines[k] for k in range(start, i + 1))
            for part in body.replace("\n", " ").split(","):
                am = re.match(rf"^({IDENT})(?:\s+as\s+({IDENT}))?$", part.strip())
                if am:
                    imports.append(Import(start + 1, module, am.group(2) or am.group(1), start, i, keep))
            i += 1
            continue
        m = re.match(r"^\s*import\s+(.*)$", line)
        if m:
            keep = KEEP_MARKER in raw_lines[i]
            for part in m.group(1).split(","):
                am = re.match(rf"^([.\w]+)(?:\s+as\s+({IDENT}))?$", part.strip())
                if am:
                    bound = am.group(2) or am.group(1).split(".")[0]
                    imports.append(Import(i + 1, am.group(1), bound, i, i, keep))
        i += 1
    return imports


def extension_info(package: Path) -> tuple[set[str], set[str]]:
    """Returns the module names that declare `__extension` blocks, and the type names they extend."""
    modules, types = set(), set()
    for path in package.rglob("*.mojo"):
        extended = re.findall(rf"^__extension\s+({IDENT})", path.read_text(), re.M)
        if extended:
            types.update(extended)
            rel = path.relative_to(package.parent).with_suffix("")
            parts = rel.parts[:-1] if rel.name == "__init__" else rel.parts
            modules.add(".".join(parts))
    return modules, types


def unused_imports(path: Path, extension_modules: set[str], extended_types: set[str]) -> list[Import]:
    raw = path.read_text()
    code_lines = strip_code(raw).split("\n")
    imports = parse_imports(raw.split("\n"), code_lines)

    unused = []
    for imp in imports:
        if imp.keep or imp.name in extended_types:
            continue
        rest = "\n".join(code_lines[: imp.start] + code_lines[imp.end + 1 :])
        if not re.search(rf"(?<!\w){re.escape(imp.name)}(?!\w)", rest):
            unused.append(imp)

    # Keep every import from an extension module when none of its names is used: the import itself may be needed.
    unused_ids = {id(imp) for imp in unused}
    for module in extension_modules:
        from_module = [imp for imp in imports if imp.module == module]
        if from_module and all(id(imp) in unused_ids for imp in from_module):
            unused = [imp for imp in unused if imp.module != module]
    return unused


def mojo_files(paths: list[str]) -> list[Path]:
    files = []
    for p in paths:
        path = Path(p)
        if not path.is_absolute():
            path = ROOT / path
        files.extend(sorted(path.rglob("*.mojo")) if path.is_dir() else [path])
    return [f for f in files if f.name != "__init__.mojo"]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("paths", nargs="*", default=DEFAULT_PATHS, help="Mojo files or directories to check.")
    args = parser.parse_args()

    extension_modules, extended_types = extension_info(ROOT / "prism")
    found = 0
    for path in mojo_files(args.paths):
        for imp in unused_imports(path, extension_modules, extended_types):
            shown = path.relative_to(ROOT) if path.is_relative_to(ROOT) else path
            print(f"{shown}:{imp.line}: unused import '{imp.name}' from {imp.module}")
            found += 1

    if found:
        print(f"\n{found} unused import(s). Remove them, or end the import line with `{KEEP_MARKER}` to keep one.")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

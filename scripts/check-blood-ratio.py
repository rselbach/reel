#!/usr/bin/env python3
"""Verify handwritten production Blood line ratio (> 90.0%) per docs/blood/README.md."""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCAN_DIRS = ("pkg", "app")
BLOOD_EXTENSIONS = {".blood"}
NATIVE_EXTENSIONS = {".m", ".mm", ".c", ".h", ".swift", ".metal"}
EXCLUDED_DIR_NAMES = {".blood", ".build", ".git", "generated", "test", "tests"}
MANIFEST_FILENAMES = {"package.blood", "workspace.blood"}
TEST_STEM_SUFFIXES = ("_tests", "_test", "_spec")
TEST_STEMS = {"tests", "test"}


def is_excluded(rel_path: Path) -> bool:
    if any(part in EXCLUDED_DIR_NAMES for part in rel_path.parts[:-1]):
        return True
    name = rel_path.name
    if name in MANIFEST_FILENAMES:
        return True
    stem = rel_path.stem
    if stem in TEST_STEMS or stem.endswith(TEST_STEM_SUFFIXES):
        return True
    return False


def classify_file(rel_path: Path) -> str | None:
    if is_excluded(rel_path):
        return None
    suffix = rel_path.suffix.lower()
    if suffix in BLOOD_EXTENSIONS:
        return "blood"
    if suffix in NATIVE_EXTENSIONS:
        return "native"
    return None


def count_lines(path: Path) -> int:
    with path.open("r", encoding="utf-8") as handle:
        return sum(1 for _ in handle)


def collect_production_files(root: Path) -> list[tuple[str, str, int]]:
    entries: list[tuple[str, str, int]] = []
    for scan_dir in SCAN_DIRS:
        base = root / scan_dir
        if not base.is_dir():
            continue
        for path in sorted(base.rglob("*")):
            if not path.is_file():
                continue
            rel_path = path.relative_to(root)
            kind = classify_file(rel_path)
            if kind is None:
                continue
            entries.append((rel_path.as_posix(), kind, count_lines(path)))
    entries.sort(key=lambda item: item[0])
    return entries


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Check handwritten production Blood source ratio "
            "(strictly > 90.0%) across pkg/ and app/."
        )
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=ROOT,
        help="Repository root directory (defaults to script parent).",
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    root = args.root.resolve()
    entries = collect_production_files(root)

    if not entries:
        print(
            "blood ratio check failed: no production source files found under pkg/ or app/",
            file=sys.stderr,
        )
        return 1

    blood_lines = sum(lines for _, kind, lines in entries if kind == "blood")
    native_lines = sum(lines for _, kind, lines in entries if kind == "native")
    total_lines = blood_lines + native_lines

    if total_lines == 0:
        print(
            "blood ratio check failed: production source files contain 0 lines",
            file=sys.stderr,
        )
        return 1

    path_width = max(len("File"), *(len(path) for path, _, _ in entries))
    lines_width = max(len("Lines"), len(str(total_lines)))

    print(f"{'File':<{path_width}}  {'Kind':<6}  {'Lines':>{lines_width}}")
    print(f"{'-' * path_width}  {'-' * 6}  {'-' * lines_width}")
    for rel_path, kind, lines in entries:
        print(f"{rel_path:<{path_width}}  {kind:<6}  {lines:>{lines_width}}")
    print(f"{'-' * path_width}  {'-' * 6}  {'-' * lines_width}")

    ratio = blood_lines / total_lines
    percentage = ratio * 100.0
    print(f"Blood production lines:  {blood_lines}")
    print(f"Native production lines: {native_lines}")
    print(f"Total production lines:  {total_lines}")
    print(f"Blood ratio:             {percentage:.2f}% (required: > 90.00%)")

    # Exact integer check for blood_lines / total_lines <= 0.90.
    if blood_lines * 10 <= total_lines * 9:
        print(
            f"blood ratio check failed: {percentage:.2f}% is not strictly above 90.00%",
            file=sys.stderr,
        )
        return 1

    return 0


if __name__ == "__main__":
    raise SystemExit(main())

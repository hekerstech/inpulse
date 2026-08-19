#!/usr/bin/env python3
"""
stub_scan.py — walks lab/payloads/** and grades each file on how "stubby" it
looks. Called from /simulate Phase 3.3.Y. Consumed by /simulate Phase 4.1b
when merging signals into improvement_candidates.json.

Usage:
  stub_scan.py <payloads_root> --output <out.json>
"""

import argparse
import json
import os
import re
import sys
from pathlib import Path


# Cleanup / infra / test scripts are out of scope for /improve regardless of
# how stubby they look. The /improve skill reads skip_reason and honors it.
SKIP_PATH_PATTERNS = [
    re.compile(r".*[/\\]scripts[/\\](cleanup|sweep|teardown|lab_setup)\.ps1$", re.I),
    re.compile(r".*[/\\]scripts[/\\]test_.*\.ps1$", re.I),
]

# File extensions the scanner knows how to reason about. Anything else is
# listed with a verdict of "unscanned" so the operator sees it exists.
SCANNABLE = {".c", ".cpp", ".cc", ".h", ".hpp",
             ".ps1", ".psm1",
             ".cs",
             ".py",
             ".js", ".ts", ".vbs",
             ".sh", ".bash"}

COMMENT_PATTERNS = {
    ".c":   [re.compile(r"^\s*//"), re.compile(r"^\s*/\*")],
    ".cpp": [re.compile(r"^\s*//"), re.compile(r"^\s*/\*")],
    ".cc":  [re.compile(r"^\s*//"), re.compile(r"^\s*/\*")],
    ".h":   [re.compile(r"^\s*//"), re.compile(r"^\s*/\*")],
    ".hpp": [re.compile(r"^\s*//"), re.compile(r"^\s*/\*")],
    ".cs":  [re.compile(r"^\s*//"), re.compile(r"^\s*/\*")],
    ".ps1": [re.compile(r"^\s*#")],
    ".psm1":[re.compile(r"^\s*#")],
    ".py":  [re.compile(r"^\s*#")],
    ".sh":  [re.compile(r"^\s*#")],
    ".bash":[re.compile(r"^\s*#")],
    ".js":  [re.compile(r"^\s*//")],
    ".ts":  [re.compile(r"^\s*//")],
    ".vbs": [re.compile(r"^\s*'")],
}


STUB_RULES = [
    ("TODO_FIXME",
     re.compile(r"\b(TODO|FIXME|XXX|HACK)\b", re.I)),
    ("placeholder_comment",
     re.compile(r"\b(stub|placeholder|dummy|not implemented|for demo|lab only)\b", re.I)),
    ("diag_logging",
     re.compile(r"\b(DIAG|TRACE:|DEBUG:)\b|\bprintf\s*\(\s*\"entering\b|\bWrite-Host\s+\"\[[A-Z_]+\]")),
    ("startup_banner",
     re.compile(r"\"thread started|\"initializing\b|\"loader running|banner|log_line\s*\(\s*\"DllMain ")),
    ("hardcoded_test_value",
     # very loose: bc1q... / 0x1234... / T12345 style test-shaped literals that are
     # NOT obvious LAB markers (we DON'T want to flag "LABLABLAB..." replacement strings)
     re.compile(r'"(bc1[qp]a{5,}|0x1234[0-9a-f]+|[T1][A-Za-z0-9]{30,}aaaa)')),
]


def verdict_for(stubbiness, has_hardcoded_test_value):
    # hardcoded_test_value alone jumps you straight to stubby regardless of count
    if stubbiness == 0 and not has_hardcoded_test_value:
        return "looks_realistic"
    if stubbiness <= 3:
        return "mildly_stubby"
    if stubbiness <= 8:
        return "stubby"
    return "obvious_stub"


def scan_file(path):
    rel = str(path)
    size = path.stat().st_size

    # skip reason takes precedence over stubbiness
    for pat in SKIP_PATH_PATTERNS:
        if pat.match(rel):
            return {
                "path":        rel,
                "bytes":       size,
                "verdict":     "skipped",
                "skip_reason": "cleanup_contract",
            }

    ext = path.suffix.lower()
    if ext not in SCANNABLE:
        return {
            "path":    rel,
            "bytes":   size,
            "verdict": "unscanned",
            "note":    f"extension {ext} not in scanner rule set",
        }

    try:
        content = path.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        return {"path": rel, "bytes": size, "verdict": "unreadable", "error": str(exc)}

    lines = content.splitlines()
    nonblank = [l for l in lines if l.strip()]
    comment_patterns = COMMENT_PATTERNS.get(ext, [])
    comment_lines = sum(
        1 for l in nonblank
        if any(p.match(l) for p in comment_patterns)
    )
    comment_density = (comment_lines / len(nonblank)) if nonblank else 0.0

    markers = {}
    for name, rx in STUB_RULES:
        hits = len(rx.findall(content))
        if hits:
            markers[name] = hits

    # Derived rules
    if comment_density > 0.35 and len(nonblank) >= 10:
        markers["excessive_comments"] = round(comment_density * 100)

    stubbiness = sum(min(v, 5) for k, v in markers.items() if k != "excessive_comments")
    if "excessive_comments" in markers:
        stubbiness += 2

    return {
        "path":       rel,
        "bytes":      size,
        "lines":      len(lines),
        "nonblank":   len(nonblank),
        "comment_density": round(comment_density, 3),
        "stub_markers": markers,
        "stubbiness": stubbiness,
        "verdict":    verdict_for(stubbiness, "hardcoded_test_value" in markers),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("root", help="Path to lab/payloads/ directory.")
    ap.add_argument("--output", required=True, help="Path for the JSON report.")
    args = ap.parse_args()

    root = Path(args.root)
    if not root.is_dir():
        print(f"error: {root} is not a directory", file=sys.stderr)
        sys.exit(1)

    results = []
    for path in sorted(root.rglob("*")):
        if path.is_file():
            # store paths relative to the campaign root where possible
            try:
                rel = path.relative_to(root.parent.parent)
            except ValueError:
                rel = path
            entry = scan_file(path)
            entry["path"] = str(rel)
            results.append(entry)

    out = {
        "version":   "1.0",
        "root":      str(root),
        "file_count": len(results),
        "files":     results,
    }
    os.makedirs(os.path.dirname(os.path.abspath(args.output)) or ".", exist_ok=True)
    with open(args.output, "w", encoding="utf-8") as f:
        json.dump(out, f, indent=2)

    # Short stdout summary for the operator
    counts = {}
    for r in results:
        counts[r["verdict"]] = counts.get(r["verdict"], 0) + 1
    print(f"stub_scan: {len(results)} files scanned")
    for verdict in ("obvious_stub", "stubby", "mildly_stubby",
                    "looks_realistic", "skipped", "unscanned", "unreadable"):
        if verdict in counts:
            print(f"  {verdict:18}  {counts[verdict]}")
    print(f"  written → {args.output}")


if __name__ == "__main__":
    main()

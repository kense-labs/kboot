#!/usr/bin/env python3
"""Verify that every kboot*::symbol referenced in docs/ and landing.py exists in packages/*/*.k."""
import glob
import os
import re
import sys

BANNED_PATTERNS = [
    (r"\bPatch\.Absent\b", "Patch.Absent (real variant is Patch.Missing)"),
    (r"\bAbsent\s*=>", "match arm Absent => (real variant is Missing =>)"),
    (r"\bkboot_ddd::uow_new\b", "kboot_ddd::uow_new (use UnitOfWork { .. } + kboot_ddd::uow_begin)"),
    (r"\bkboot_ddd::uow_record\b", "kboot_ddd::uow_record (use EventCollector + collector_record + uow_stage_events)"),
    (r"\bkboot_orm::cas_update\b", "kboot_orm::cas_update (real fn is kboot_orm::db_cas_version)"),
    (r"\bkboot_realtime::ws_hub_broadcast\b(?!_)", "kboot_realtime::ws_hub_broadcast (real fn is ws_hub_broadcast_text)"),
    (r"\bawait\s+yield_now\s*\(\s*\)\s*;", "unnecessary await yield_now(); boilerplate in async fn"),
]


def collect_symbols(root):
    all_mod_idents = {}
    for p in glob.glob(os.path.join(root, "packages", "*", "*.k")):
        mod = os.path.splitext(os.path.basename(p))[0]
        text = open(p, encoding="utf-8").read()
        s = all_mod_idents.setdefault(mod, set())
        for m in re.finditer(
            r"^(?:root\s+struct|struct|enum|trait|(?:(?:checkfree|abortfree|total|nowrap|inline|async|recursive)\s+)*fn|decorator|const|type|let)\s+([A-Za-z_][A-Za-z0-9_]*)",
            text,
            re.M,
        ):
            s.add(m.group(1))
        for m in re.finditer(r"^\s*(?:(?:checkfree|abortfree|total|nowrap|inline|async|recursive)\s+)*fn\s+([A-Za-z_][A-Za-z0-9_]*)\s*[<(]", text, re.M):
            s.add(m.group(1))
    if "prelude" in all_mod_idents:
        all_mod_idents.setdefault("kboot", set()).update(all_mod_idents["prelude"])
    return all_mod_idents


def verify_all(root):
    all_mod_idents = collect_symbols(root)
    mods = [m for m in all_mod_idents if m.startswith("kboot")]
    pat = re.compile(r"\b(" + "|".join(sorted(mods, key=len, reverse=True)) + r")::([A-Za-z_][A-Za-z0-9_]*)")

    errors = []
    targets = sorted(
        glob.glob(os.path.join(root, "docs", "**", "*.md"), recursive=True)
        + [os.path.join(root, "docs", "site", "landing.py")]
    )
    for path in targets:
        rel = os.path.relpath(path, root)
        text = open(path, encoding="utf-8").read()
        for line_no, line in enumerate(text.splitlines(), 1):
            for m in pat.finditer(line):
                mod, sym = m.group(1), m.group(2)
                if sym not in all_mod_idents.get(mod, set()):
                    errors.append(f"{rel}:{line_no}: unresolved symbol `{mod}::{sym}`")
            for bpat, msg in BANNED_PATTERNS:
                if re.search(bpat, line):
                    errors.append(f"{rel}:{line_no}: stale API `{msg}`")
    if errors:
        print(f"API doc verification FAILED ({len(errors)} issue(s)):")
        for e in errors[:40]:
            print("  " + e)
        if len(errors) > 40:
            print(f"  ... and {len(errors) - 40} more")
        return False
    print(f"API doc verification passed: {len(targets)} files checked against {sum(len(v) for v in all_mod_idents.values())} exported symbols (0 issues)")
    return True


if __name__ == "__main__":
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    if not verify_all(root):
        sys.exit(1)

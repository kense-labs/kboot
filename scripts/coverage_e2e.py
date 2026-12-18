#!/usr/bin/env python3
"""KBoot full-platform source-based coverage collector, honest-denominator auditor & gate.

Uses `k build --coverage` (#line + Clang -fprofile-instr-generate -fcoverage-mapping),
`llvm-profdata`, and `llvm-cov` across all package tests, full-platform E2E tests,
kpm multi-process race E2E, and `kboot dev` E2E.

Honest Denominator Policy:
K dead-strips uncalled functions at C codegen time. Any owned function in
`packages/*/*.k` that is NEVER compiled into ANY instrumented binary has its
executable body lines added as UNCOVERED lines in the denominator, preventing
dead-strip coverage inflation.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
K_BIN = Path(os.environ.get("K", "/Volumes/GXF-Q-8T/kense/kcl/build/k"))
LINE_RE = re.compile(r'^#line\s+(\d+)\s+"([^"]+)"')
FN_RE = re.compile(r'^\s*(?:pub\s+)?(?:async\s+)?(?:export\s+)?fn\s+([A-Za-z0-9_:]+)\s*(?:<|\()')


def find_llvm_tool(name: str) -> list[str]:
    if sys.platform == "darwin":
        r = subprocess.run(["xcrun", "--find", name], capture_output=True, text=True)
        if r.returncode == 0 and r.stdout.strip():
            return ["xcrun", name]
    found = shutil.which(name)
    if found:
        return [found]
    raise RuntimeError(f"Could not find LLVM tool '{name}'")


def run_cmd(
    cmd: list[str],
    *,
    cwd: Path = ROOT,
    env: dict[str, str] | None = None,
    check: bool = True,
    capture: bool = False,
) -> subprocess.CompletedProcess:
    return subprocess.run(
        cmd,
        cwd=cwd,
        env=env,
        check=check,
        capture_output=capture,
        text=True,
        encoding="utf-8",
        errors="replace",
    )


def strip_line_comments_and_strings(line: str) -> str:
    out: list[str] = []
    i = 0
    n = len(line)
    in_str = False
    in_chr = False
    while i < n:
        ch = line[i]
        if in_str:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if in_chr:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == "'":
                in_chr = False
            i += 1
            continue
        if ch == "/" and i + 1 < n and line[i + 1] == "/":
            break
        if ch == '"':
            in_str = True
            i += 1
            continue
        if ch == "'":
            in_chr = True
            i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def parse_k_functions(path: Path) -> list[dict]:
    """Return list of {name, start, end, body_lines} for top-level functions in a .k file."""
    lines = path.read_text(encoding="utf-8", errors="ignore").splitlines()
    fns: list[dict] = []
    i = 0
    n = len(lines)
    depth = 0
    while i < n:
        raw = lines[i]
        clean = strip_line_comments_and_strings(raw)
        if depth == 0:
            m = FN_RE.match(clean)
            if m:
                name = m.group(1)
                start = i + 1
                # Find opening brace (possibly on subsequent lines)
                fn_depth = 0
                saw_brace = False
                j = i
                while j < n:
                    c2 = strip_line_comments_and_strings(lines[j])
                    for ch in c2:
                        if ch == "{":
                            fn_depth += 1
                            saw_brace = True
                        elif ch == "}":
                            fn_depth -= 1
                    if saw_brace and fn_depth == 0:
                        break
                    if not saw_brace and ";" in c2:
                        # Extern declaration without body
                        break
                    j += 1
                if saw_brace:
                    end = min(j + 1, n)
                    body_lines: list[int] = []
                    for ln_idx in range(start, end + 1):
                        s = strip_line_comments_and_strings(lines[ln_idx - 1]).strip()
                        if not s or s in {"{", "}", "};", ");"}:
                            continue
                        if ln_idx == start and s.endswith("{"):
                            # Skip pure signature line; executable statements start inside body
                            continue
                        body_lines.append(ln_idx)
                    fns.append({
                        "name": name,
                        "start": start,
                        "end": end,
                        "body_lines": body_lines,
                    })
                    i = j + 1
                    depth = 0
                    continue
        for ch in clean:
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth = max(0, depth - 1)
        i += 1
    return fns


def discover_owned_k_files() -> list[str]:
    files: list[str] = []
    for pkg_dir in sorted((ROOT / "packages").iterdir()):
        if not pkg_dir.is_dir():
            continue
        for kfile in sorted(pkg_dir.glob("*.k")):
            if kfile.name == "prelude.k":
                continue
            rel = str(kfile.relative_to(ROOT)).replace("\\", "/")
            files.append(rel)
    return files


def discover_test_targets() -> list[tuple[str, Path, Path]]:
    """Return (label, pkg_dir, test_file) for all packages/*/tests/test_*.k + tests/e2e/test_*.k."""
    targets: list[tuple[str, Path, Path]] = []
    for pkg_dir in sorted((ROOT / "packages").iterdir()):
        tests_dir = pkg_dir / "tests"
        if not tests_dir.is_dir():
            continue
        for tf in sorted(tests_dir.glob("test_*.k")):
            label = f"{pkg_dir.name}__{tf.stem}"
            targets.append((label, pkg_dir, tf))
    e2e_dir = ROOT / "tests" / "e2e"
    if e2e_dir.is_dir():
        for tf in sorted(e2e_dir.glob("test_*.k")):
            targets.append((f"e2e__{tf.stem}", e2e_dir, tf))
    return targets


def build_coverage_binary(src_dir: Path, src_rel: str, out_bin: Path) -> tuple[str, int, str]:
    cmd = [str(K_BIN), "build", src_rel, "--coverage", "-o", str(out_bin)]
    res = run_cmd(cmd, cwd=src_dir, check=False, capture=True)
    return out_bin.name, res.returncode, (res.stdout + res.stderr).strip()


def run_test_binary(bin_path: Path, cwd: Path, prof_dir: Path) -> tuple[str, int, str]:
    env = os.environ.copy()
    env["LLVM_PROFILE_FILE"] = str(prof_dir / f"{bin_path.name}-%p-%m.profraw")
    try:
        res = subprocess.run(
            [str(bin_path)],
            cwd=cwd,
            env=env,
            check=False,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=60,
        )
        return bin_path.name, res.returncode, (res.stdout + res.stderr).strip()
    except subprocess.TimeoutExpired:
        return bin_path.name, 124, "TIMEOUT after 60s"


def collect_k_coverage(
    cov_dir: Path,
    bins: list[tuple[Path, Path]],
    owned_files: set[str],
) -> dict[str, dict[int, int]]:
    prof_dir = cov_dir / "prof"
    profraws = sorted(prof_dir.glob("*.profraw"))
    if not profraws:
        raise RuntimeError(f"No .profraw files produced in {prof_dir}")
    profdata = cov_dir / "merged.profdata"
    llvm_profdata = find_llvm_tool("llvm-profdata")
    llvm_cov = find_llvm_tool("llvm-cov")
    prof_list = cov_dir / "profraw_list.txt"
    prof_list.write_text("\n".join(str(p) for p in profraws) + "\n", encoding="utf-8")
    run_cmd([*llvm_profdata, "merge", "-sparse", "-f", str(prof_list), "-o", str(profdata)])

    root_prefix = str(ROOT.resolve()).replace("\\", "/") + "/"
    c_line_maps: dict[tuple[str, str], dict[int, tuple[str, int]]] = {}
    k_counts: dict[str, dict[int, int]] = {}

    def get_c_to_k_map(c_path: str, src_dir: Path) -> dict[int, tuple[str, int]]:
        key = (c_path, str(src_dir))
        if key in c_line_maps:
            return c_line_maps[key]
        mapping: dict[int, tuple[str, int]] = {}
        p = Path(c_path)
        if p.is_file():
            cur_file: str | None = None
            cur_k_line = 0
            for idx, raw in enumerate(p.read_text(encoding="utf-8", errors="ignore").splitlines(), 1):
                m = LINE_RE.match(raw)
                if m:
                    ln = int(m.group(1))
                    raw_path = m.group(2).replace("\\", "/")
                    if not raw_path.startswith("/") and not raw_path.startswith("<"):
                        cand = (src_dir / raw_path).resolve()
                        norm = str(cand).replace("\\", "/")
                    else:
                        norm = raw_path
                    if norm.startswith(root_prefix):
                        rel = norm[len(root_prefix):]
                        if rel in owned_files:
                            cur_file = rel
                            cur_k_line = ln
                        else:
                            cur_file = None
                    else:
                        cur_file = None
                elif cur_file is not None:
                    mapping[idx] = (cur_file, cur_k_line)
        c_line_maps[key] = mapping
        return mapping

    def export_one(item: tuple[Path, Path]) -> tuple[Path, Path, str]:
        b, src_dir = item
        cmd = [*llvm_cov, "export", str(b), f"-instr-profile={profdata}"]
        res = run_cmd(cmd, capture=True, check=False)
        return b, src_dir, (res.stdout if res.returncode == 0 else "")

    with ThreadPoolExecutor(max_workers=min(8, max(1, len(bins)))) as pool:
        exported = list(pool.map(export_one, bins))

    for _b, src_dir, stdout in exported:
        if not stdout.strip():
            continue
        data = json.loads(stdout)
        for d in data.get("data", []):
            for f in d.get("files", []):
                c_path = f["filename"]
                if not c_path.endswith(".c") or Path(c_path).name == "k_runtime.c":
                    continue
                cmap = get_c_to_k_map(c_path, src_dir)
                if not cmap:
                    continue
                segs = f.get("segments", [])
                for i, seg in enumerate(segs):
                    line, _col, count, has_count, _is_entry = seg[:5]
                    is_gap = seg[5] if len(seg) > 5 else False
                    if not has_count or is_gap:
                        continue
                    next_line = segs[i + 1][0] if i + 1 < len(segs) else line
                    end_excl = next_line if next_line > line else line + 1
                    for c_ln in range(line, end_excl):
                        hit = cmap.get(c_ln)
                        if hit is None:
                            continue
                        kf, kln = hit
                        fm = k_counts.setdefault(kf, {})
                        prev = fm.get(kln)
                        if prev is None or count > prev:
                            fm[kln] = count
    return k_counts


def pct(cov: int, tot: int) -> float:
    return (cov / tot * 100.0) if tot else 100.0


def main() -> int:
    ap = argparse.ArgumentParser(description="KBoot source-based E2E coverage runner & gate.")
    ap.add_argument("--cov-dir", type=Path, default=ROOT / "build" / "cov")
    ap.add_argument("--pkg", type=str, default="", help="Only measure a single package (fast inner loop)")
    ap.add_argument("--skip-cluster-e2e", action="store_true", help="Skip kpm race + dev server E2E")
    ap.add_argument("--json-out", type=Path, default=None)
    ap.add_argument("--show-gaps", action="store_true", help="Print uncovered lines and uncompiled fns per file")
    ap.add_argument("--enforce-min", type=float, default=0.0, help="Enforce minimum overall honest line coverage %")
    ap.add_argument("--enforce-per-pkg", type=float, default=0.0, help="Enforce minimum per-package honest line coverage %")
    ap.add_argument("--enforce-fn-min", type=float, default=0.0, help="Enforce minimum overall function coverage %")
    args = ap.parse_args()

    cov_dir: Path = args.cov_dir.resolve()
    bins_dir = cov_dir / "bins"
    prof_dir = cov_dir / "prof"
    if cov_dir.exists():
        shutil.rmtree(cov_dir)
    bins_dir.mkdir(parents=True, exist_ok=True)
    prof_dir.mkdir(parents=True, exist_ok=True)

    owned_files = discover_owned_k_files()
    test_targets = discover_test_targets()
    if args.pkg:
        owned_files = [f for f in owned_files if f.split("/")[1] == args.pkg]
        test_targets = [t for t in test_targets if t[1].name == args.pkg]
        args.skip_cluster_e2e = True

    # Build all test binaries + kboot CLI binary in parallel
    build_jobs: list[tuple[Path, str, Path]] = []
    run_jobs: list[tuple[Path, Path]] = []
    cov_bins: list[tuple[Path, Path]] = []
    for label, pkg_dir, tf in test_targets:
        out_bin = bins_dir / label
        rel = str(tf.relative_to(pkg_dir))
        build_jobs.append((pkg_dir, rel, out_bin))
        run_jobs.append((out_bin, pkg_dir))
        cov_bins.append((out_bin, pkg_dir))

    cli_bin = bins_dir / "kboot"
    if not args.pkg or args.pkg == "kboot-cli":
        cli_dir = ROOT / "packages" / "kboot-cli"
        build_jobs.append((cli_dir, "main.k", cli_bin))
        cov_bins.append((cli_bin, cli_dir))

    print(f"=== [1/4] Building {len(build_jobs)} coverage-instrumented K binaries ===")
    with ThreadPoolExecutor(max_workers=min(6, max(1, len(build_jobs)))) as pool:
        futs = [pool.submit(build_coverage_binary, d, s, o) for d, s, o in build_jobs]
        build_failed = False
        for fut in futs:
            name, rc, out = fut.result()
            if rc != 0:
                print(f"[BUILD FAIL] {name}:\n{out}", file=sys.stderr)
                build_failed = True
        if build_failed:
            return 1

    print(f"=== [2/4] Running {len(run_jobs)} package unit & E2E test suites ===")
    test_failed = False
    for bin_path, cwd in run_jobs:
        name, rc, out = run_test_binary(bin_path, cwd, prof_dir)
        if rc != 0:
            print(f"[TEST FAIL] {name} (rc={rc}):\n{out}", file=sys.stderr)
            test_failed = True
        else:
            first_line = out.splitlines()[-1] if out.splitlines() else "OK"
            print(f"  [PASS] {name}: {first_line}")
    if test_failed:
        return 1

    if not args.skip_cluster_e2e:
        print("=== [3/4] Running kpm cluster race E2E + kboot dev E2E with --coverage ===")
        env = os.environ.copy()
        env["K_BUILD_FLAGS"] = "--coverage"
        env["LLVM_PROFILE_FILE"] = str(prof_dir / "kpm-race-%p-%m.profraw")
        r1 = run_cmd(["bash", "tests/kpm_cluster/run_kpm_race_e2e.sh"], cwd=ROOT, env=env, check=False)
        if r1.returncode != 0:
            print("[E2E FAIL] run_kpm_race_e2e.sh failed", file=sys.stderr)
            return 1
        cluster_dir = ROOT / "tests" / "kpm_cluster"
        for bname in ("ledger-svc", "gateway-svc"):
            src_b = cluster_dir / "build" / bname
            if src_b.is_file():
                dst_b = bins_dir / bname
                shutil.copy2(src_b, dst_b)
                cov_bins.append((dst_b, cluster_dir))

        env2 = os.environ.copy()
        env2["KBOOT_BIN"] = str(cli_bin)
        env2["LLVM_PROFILE_FILE"] = str(prof_dir / "kboot-dev-%p-%m.profraw")
        r2 = run_cmd(["bash", "tests/kpm_cluster/test_kboot_dev_e2e.sh"], cwd=ROOT, env=env2, check=False)
        if r2.returncode != 0:
            print("[E2E FAIL] test_kboot_dev_e2e.sh failed", file=sys.stderr)
            return 1

    print("=== [4/4] Merging LLVM profiles and computing honest K source coverage ===")
    k_counts = collect_k_coverage(cov_dir, cov_bins, set(owned_files))

    pkg_stats: dict[str, dict] = {}
    file_reports: list[dict] = []
    tot_cov = 0
    tot_compiled = 0
    tot_uncompiled_lines = 0
    tot_fns = 0
    tot_cov_fns = 0

    for rel in owned_files:
        pkg = rel.split("/")[1]
        fm = k_counts.get(rel, {})
        fns = parse_k_functions(ROOT / rel)

        compiled_tot = len(fm)
        compiled_cov = sum(1 for v in fm.values() if v > 0)
        missed_compiled = sorted(ln for ln, v in fm.items() if v == 0)

        uncompiled_fns: list[dict] = []
        uncompiled_lines = 0
        cov_fns = 0
        for fn in fns:
            fn_lines = [ln for ln in fm if fn["start"] <= ln <= fn["end"]]
            if not fn_lines:
                blen = max(1, len(fn["body_lines"]))
                uncompiled_fns.append({
                    "name": fn["name"],
                    "start": fn["start"],
                    "end": fn["end"],
                    "body_lines": blen,
                })
                uncompiled_lines += blen
            else:
                if any(fm[ln] > 0 for ln in fn_lines):
                    cov_fns += 1

        honest_tot = compiled_tot + uncompiled_lines
        file_rep = {
            "file": rel,
            "package": pkg,
            "compiled_covered": compiled_cov,
            "compiled_total": compiled_tot,
            "uncompiled_fn_lines": uncompiled_lines,
            "honest_total": honest_tot,
            "llvm_line_pct": round(pct(compiled_cov, compiled_tot), 2),
            "honest_line_pct": round(pct(compiled_cov, honest_tot), 2),
            "fn_covered": cov_fns,
            "fn_total": len(fns),
            "fn_pct": round(pct(cov_fns, len(fns)), 2),
            "missed_lines": missed_compiled,
            "uncompiled_fns": uncompiled_fns,
        }
        file_reports.append(file_rep)

        ps = pkg_stats.setdefault(pkg, {
            "compiled_covered": 0,
            "compiled_total": 0,
            "uncompiled_fn_lines": 0,
            "honest_total": 0,
            "fn_covered": 0,
            "fn_total": 0,
        })
        ps["compiled_covered"] += compiled_cov
        ps["compiled_total"] += compiled_tot
        ps["uncompiled_fn_lines"] += uncompiled_lines
        ps["honest_total"] += honest_tot
        ps["fn_covered"] += cov_fns
        ps["fn_total"] += len(fns)

        tot_cov += compiled_cov
        tot_compiled += compiled_tot
        tot_uncompiled_lines += uncompiled_lines
        tot_fns += len(fns)
        tot_cov_fns += cov_fns

    tot_honest = tot_compiled + tot_uncompiled_lines
    overall_llvm = pct(tot_cov, tot_compiled)
    overall_honest = pct(tot_cov, tot_honest)
    overall_fn = pct(tot_cov_fns, tot_fns)

    print("\n" + "=" * 86)
    print(f"{'Package':<18} {'Honest%':>8} {'Cov/Honest':>13} {'LLVM%':>8} {'Fn%':>8} {'FnCov':>9} {'Missed':>7} {'DeadFns':>7}")
    print("-" * 86)
    for pkg, ps in sorted(pkg_stats.items()):
        hp = pct(ps["compiled_covered"], ps["honest_total"])
        lp = pct(ps["compiled_covered"], ps["compiled_total"])
        fp = pct(ps["fn_covered"], ps["fn_total"])
        missed = ps["honest_total"] - ps["compiled_covered"]
        dead_fns = sum(len(r["uncompiled_fns"]) for r in file_reports if r["package"] == pkg)
        print(
            f"{pkg:<18} {hp:7.2f}% {ps['compiled_covered']:5d}/{ps['honest_total']:<6d} "
            f"{lp:7.2f}% {fp:7.2f}% {ps['fn_covered']:3d}/{ps['fn_total']:<4d} {missed:7d} {dead_fns:7d}"
        )
    print("-" * 86)
    print(
        f"{'TOTAL':<18} {overall_honest:7.2f}% {tot_cov:5d}/{tot_honest:<6d} "
        f"{overall_llvm:7.2f}% {overall_fn:7.2f}% {tot_cov_fns:3d}/{tot_fns:<4d} "
        f"{tot_honest - tot_cov:7d} {sum(len(r['uncompiled_fns']) for r in file_reports):7d}"
    )
    print("=" * 86)

    if args.show_gaps:
        print("\n=== Detailed Coverage Gaps ===")
        for r in file_reports:
            if r["missed_lines"] or r["uncompiled_fns"]:
                print(f"\n[{r['file']}] honest={r['honest_line_pct']:.2f}% llvm={r['llvm_line_pct']:.2f}% fn={r['fn_pct']:.2f}%")
                if r["uncompiled_fns"]:
                    names = [f"{f['name']}(L{f['start']}-L{f['end']},{f['body_lines']}L)" for f in r["uncompiled_fns"]]
                    print(f"  Uncompiled fns ({len(names)}): " + ", ".join(names))
                if r["missed_lines"]:
                    print(f"  Missed lines ({len(r['missed_lines'])}): {r['missed_lines']}")

    summary = {
        "overall": {
            "compiled_covered": tot_cov,
            "compiled_total": tot_compiled,
            "uncompiled_fn_lines": tot_uncompiled_lines,
            "honest_total": tot_honest,
            "llvm_line_pct": round(overall_llvm, 2),
            "honest_line_pct": round(overall_honest, 2),
            "fn_covered": tot_cov_fns,
            "fn_total": tot_fns,
            "fn_pct": round(overall_fn, 2),
        },
        "packages": {
            pkg: {
                **ps,
                "honest_line_pct": round(pct(ps["compiled_covered"], ps["honest_total"]), 2),
                "llvm_line_pct": round(pct(ps["compiled_covered"], ps["compiled_total"]), 2),
                "fn_pct": round(pct(ps["fn_covered"], ps["fn_total"]), 2),
            }
            for pkg, ps in sorted(pkg_stats.items())
        },
        "files": file_reports,
    }
    json_out = args.json_out or (cov_dir / "summary.json")
    json_out.write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(f"\nCoverage report saved to {json_out}")

    failed = False
    if args.enforce_min > 0 and overall_honest < args.enforce_min:
        print(f"GATE FAIL: overall honest line coverage {overall_honest:.2f}% < {args.enforce_min:.2f}%", file=sys.stderr)
        failed = True
    if args.enforce_fn_min > 0 and overall_fn < args.enforce_fn_min:
        print(f"GATE FAIL: overall function coverage {overall_fn:.2f}% < {args.enforce_fn_min:.2f}%", file=sys.stderr)
        failed = True
    if args.enforce_per_pkg > 0:
        for pkg, ps in sorted(pkg_stats.items()):
            hp = pct(ps["compiled_covered"], ps["honest_total"])
            if hp < args.enforce_per_pkg:
                print(f"GATE FAIL: package '{pkg}' honest line coverage {hp:.2f}% < {args.enforce_per_pkg:.2f}%", file=sys.stderr)
                failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())

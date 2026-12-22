"""Translate concrete storage sizes and indexed loops from the pinned K sources."""
import hashlib
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1] / "packages"


def read(name, digest):
    path = ROOT / name / (name.replace("-", "_") + ".k")
    raw = path.read_bytes()
    if hashlib.sha256(raw).hexdigest() != digest:
        raise ValueError(f"review source changes before refreshing the proof for {path}")
    return raw.decode()


def number(src, pattern):
    match, = re.findall(pattern, src)
    return int(match)


def snapshot(src):
    pool = number(src, r"var g_orm_pool: SqliteConnSlot\[(\d+)\]")
    cache = number(src, r"cache: StmtCacheSlot\[(\d+)\]")
    limit = number(src, r"let ORM_POOL_CAP: i64 = (\d+);")
    bound = number(src, r"let STMT_CACHE_CAP: i64 = (\d+);")
    body = src.split("fn db_restore_from_file(", 1)[1].split("\n}", 1)[0]
    if "db.handle == 0 || db.handle > (ORM_POOL_CAP as u64)" not in body:
        raise ValueError("unexpected handle validation")
    offset = number(body, r"let idx = \(db.handle - (\d+)\) as i64;")
    loop, = re.findall(r"for i in (STMT_CACHE_CAP|\d+) \{\s+if g_orm_pool\[idx\].cache\[i\]", body)
    n = bound if loop == "STMT_CACHE_CAP" else int(loop)
    return f"""
(declare-const handle Int)
(declare-const i Int)
(define-fun idx () Int (- handle {offset}))
(assert (and (<= 1 handle {limit}) (<= 0 i) (< i {n})))
(assert (or (< idx 0) (>= idx {pool}) (>= i {cache}) (distinct {n} {cache})))
"""


def throttle(src):
    cap = number(src, r"const THROTTLE_CAPACITY: i64 = (\d+);")
    stride = number(src, r"const THROTTLE_SLOT_BYTES: i64 = (\d+);")
    body = src.split("fn throttle_limiter_new()", 1)[1].split("// 4 atomic i64s", 1)[0]
    if "ffi::alloc(THROTTLE_CAPACITY * THROTTLE_SLOT_BYTES)" not in body:
        raise ValueError("unrecognized allocation")
    if "let first = (fingerprint % (THROTTLE_CAPACITY as u64)) as i64;" not in body:
        raise ValueError("unrecognized hash bucket indexing")
    if "for i in THROTTLE_CAPACITY {" not in body:
        raise ValueError("unrecognized traversal")
    limit, = re.findall(r"let offset = \(\(first \+ i\) % (THROTTLE_CAPACITY|\d+)\) \* THROTTLE_SLOT_BYTES;", body)
    mod = cap if limit == "THROTTLE_CAPACITY" else int(limit)
    offsets = re.findall(r"ffi::atomic_(?:load|store)_i64\((?:base|free_slot)(?: \+ (\d+))?[,)]", body)
    if len(offsets) != 9:
        raise ValueError("unexpected atomic access count")
    fields = " ".join(f"(= field {int(x or 0)})" for x in offsets)
    return f"""
(declare-const fingerprint Int)
(declare-const i Int)
(declare-const field Int)
(assert (and (<= 0 fingerprint 18446744073709551615) (<= 0 i) (< i {cap})))
(assert (or {fields}))
(define-fun address () Int (+ (* (mod (+ (mod fingerprint {cap}) i) {mod}) {stride}) field))
(assert (or (distinct (mod address 8) 0) (> (+ address 8) (* {cap} {stride})) (> (+ field 8) {stride})))
"""


def check(translate, src, mutations):
    for mutation in [None, *mutations]:
        code = src
        if mutation:
            old, new = mutation
            if src.count(old) != 1:
                raise ValueError(f"mutation site drift {old}")
            code = src.replace(old, new)
        smt = "(set-logic QF_LIA)\n" + translate(code) + "(check-sat)\n"
        if mutation:
            smt += "(get-model)\n"
        result = subprocess.run(["z3", "-in"], input=smt, text=True, capture_output=True, timeout=20, check=True)
        expected = "sat" if mutation else "unsat"
        if result.stderr or result.stdout.splitlines()[0] != expected or (mutation and "define-fun" not in result.stdout):
            raise ValueError((mutation, result.stdout, result.stderr))
        print(translate.__name__, mutation, result.stdout.strip())


if __name__ == "__main__":
    check(snapshot, read("kboot-orm", "ffcdde0c1183acdf3610a7bdf98998c9157dd497db24314aa0bf02edb93a745e"), [
        ("let STMT_CACHE_CAP: i64 = 32;", "let STMT_CACHE_CAP: i64 = 64;"),
        ("let ORM_POOL_CAP: i64 = 32;", "let ORM_POOL_CAP: i64 = 33;"),
        ("let STMT_CACHE_CAP: i64 = 32;", "let STMT_CACHE_CAP: i64 = 31;"),
    ])
    check(throttle, read("kboot-http", "419934cf81a30182d76283e4628bf4d5c6587637653e6a1a7af524c3e2fed6be"), [
        ("const THROTTLE_SLOT_BYTES: i64 = 32;", "const THROTTLE_SLOT_BYTES: i64 = 24;"),
        ("free_slot + 24, window_ms", "free_slot + 25, window_ms"),
        ("(first + i) % THROTTLE_CAPACITY", "(first + i) % 4097"),
    ])

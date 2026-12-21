# Interactive Internals Lab (KBoot, Byte by Byte)

Inspired by [K, Byte by Byte](https://kense-labs.github.io/klang/docs/byte_by_byte.html), this lab gathers **6 zero-dependency KUI-native simulators** so you can click, step, type live inputs, and inspect KBoot's 64-byte cache lines, single-register Prefix8 routing, stackless coroutine LIFO `using` unwinds, 128B bitmask LUT validation, TLA+ `lease_epoch` zombie fencing, and K's native 3-phase `k verify` mathematical proof gate.

---

## 1. 64-Byte Cache Lines & Cross-Core False Sharing (`pool_create_raw`)

Toggle **KBoot `(wid + 1) * 64` stride isolation** vs **naive packed 8B counters** and click **4-Core Burst** to watch MESI state transitions (`M / E / I`) and RFO invalidation stalls live (see [《KBoot via K》 Ch 2](kboot-via-k/ch02-memory-hierarchy-cache-lines.md)):

<!-- KB_LAB:cache_line -->

---

## 2. Prefix8 Single-Instruction `u64` Route Matcher (`80.13M ops/s`)

Type any HTTP path or pick a preset to watch its first 8 bytes pack into one little-endian `u64` register and reject non-matching routes in **one `CMP` instruction** with zero allocations (see [《KBoot via K》 Ch 7](kboot-via-k/ch07-prefix8-routing-and-guards.md)):

<!-- KB_LAB:prefix8 -->

---

## 3. Stackless Coroutine Cancel & LIFO `using` / `dispose()` Unwind

Compare normal commit vs mid-`await` cancellation during a PG query or downstream RPC timeout, verifying `AsyncTaskCancelDispose.tla`'s **strict LIFO unwind, automatic rollback, and zero resource leaks** (see [《KBoot via K》 Ch 5](kboot-via-k/ch05-coroutines-task-scope-unwind.md)):

<!-- KB_LAB:coroutine_unwind -->

---

## 4. Branchless 128B ASCII Bitmask LUT Validator (`checkfree fn`)

Type any string or click **Inject Bad Input**, then **Scan Bytes** to watch `VAL_ASCII_MASK[128]` (exactly 2 L1d cache lines) classify `@Email`, `@Slug`, `@Uuid`, and `is_safe_sql_ident` with **0 bounds checks and 0 range branches** (see [《KBoot via K》 Ch 9](kboot-via-k/ch09-branchless-lut-validation-and-codec.md)):

<!-- KB_LAB:lut_validate -->

---

## 5. TLA+ `lease_epoch` Fencing & Zombie Worker Interception

Step through the classic `JobQueueLease.tla` race: Worker A pauses past lease expiry, Worker B advances `lease_epoch=2`, and Zombie A's late ACK is rejected with `409` by `WHERE id=? AND lease_epoch=?` (see [《KBoot via K》 Ch 16](kboot-via-k/ch16-queues-zombie-fencing-worker-pools.md)):

<!-- KB_LAB:tla_lease_fence -->

---

## 6. K Native 3-Phase Mathematical Proof Gate (`k verify --solver builtin`)

Switch between **Valid Contract**, **Vacuous Precondition**, **Tautological Weak-Spec**, and **i64 Overflow Counterexample** to watch K's zero-dependency built-in prover enforce fail-closed verification (see [Native Formal Verification · Ch 03](formal-verification/k-verify-gate-and-ci.md)):

<!-- KB_LAB:k_verify_gate -->

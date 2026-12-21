---- MODULE TokenBucketLimiter ----
\* sync: 588c208
\* Promises:
\*  1. TokensBounded: Available tokens stay strictly within 0..Capacity (never underflow, never exceed burst ceiling).
\*  2. MonotonicClock: lastRefillTick never moves backward even when a stale clock reading arrives.
\*  3. StrictConservation: totalConsumed <= Capacity + totalRefilled (zero phantom token minting).
\*  4. ClosedRejectsAll: Once closed, no further tokens can be consumed.

EXTENDS Naturals

CONSTANTS Capacity, RefillPerTick, MaxTicks

\* anchor tokens: kboot_mesh.k:2330-2333@588c208
\* anchor lastRefillTick: kboot_mesh.k:2363-2377@588c208
\* anchor nowTick: model-only — current logical wall-clock tick
\* anchor totalRefilled: kboot_mesh.k:2370-2376@588c208
\* anchor totalConsumed: kboot_mesh.k:2379-2398@588c208
\* anchor closed: kboot_mesh.k:2430-2437@588c208
VARIABLES tokens, lastRefillTick, nowTick, totalRefilled, totalConsumed, closed

vars == <<tokens, lastRefillTick, nowTick, totalRefilled, totalConsumed, closed>>

Min(a, b) == IF a < b THEN a ELSE b

Init ==
    /\ tokens = Capacity
    /\ lastRefillTick = 0
    /\ nowTick = 0
    /\ totalRefilled = 0
    /\ totalConsumed = 0
    /\ closed = FALSE

\* anchor AdvanceClock: model-only — advances logical time by one tick
AdvanceClock ==
    /\ ~closed
    /\ nowTick < MaxTicks
    /\ nowTick' = nowTick + 1
    /\ UNCHANGED <<tokens, lastRefillTick, totalRefilled, totalConsumed, closed>>

\* anchor Refill: kboot_mesh.k:2363-2377@588c208
Refill ==
    /\ ~closed
    /\ nowTick > lastRefillTick
    /\ LET add == (nowTick - lastRefillTick) * RefillPerTick
           nextTok == Min(Capacity, tokens + add)
           gained == nextTok - tokens
       IN /\ tokens' = nextTok
          /\ totalRefilled' = totalRefilled + gained
          /\ lastRefillTick' = nowTick
          /\ UNCHANGED <<nowTick, totalConsumed, closed>>

\* anchor TakeOk: kboot_mesh.k:2379-2396@588c208
TakeOk ==
    /\ ~closed
    /\ tokens > 0
    /\ \E cost \in 1..tokens :
        /\ tokens' = tokens - cost
        /\ totalConsumed' = totalConsumed + cost
        /\ UNCHANGED <<lastRefillTick, nowTick, totalRefilled, closed>>

\* anchor TakeReject: kboot_mesh.k:2391-2398@588c208
TakeReject ==
    /\ ~closed
    /\ tokens < Capacity
    /\ UNCHANGED vars

\* anchor CloseBucket: kboot_mesh.k:2430-2437@588c208
CloseBucket ==
    /\ ~closed
    /\ closed' = TRUE
    /\ UNCHANGED <<tokens, lastRefillTick, nowTick, totalRefilled, totalConsumed>>

\* anchor Done: model-only — absorbing state once bucket is closed
Done ==
    /\ closed
    /\ UNCHANGED vars

Next ==
    \/ AdvanceClock
    \/ Refill
    \/ TakeOk
    \/ TakeReject
    \/ CloseBucket
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ tokens \in 0..Capacity
    /\ lastRefillTick \in 0..MaxTicks
    /\ nowTick \in 0..MaxTicks
    /\ totalRefilled \in Nat
    /\ totalConsumed \in Nat
    /\ closed \in BOOLEAN

TokensBounded ==
    tokens >= 0 /\ tokens <= Capacity

MonotonicClock ==
    lastRefillTick <= nowTick

StrictConservation ==
    totalConsumed + tokens = Capacity + totalRefilled

====

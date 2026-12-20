---- MODULE LayeredCacheInvalidation ----
\* sync: ab5ffc6
\* Promises:
\*  1. NoStaleReadAfterInvalidate: A read hit from L1 never returns a value that diverges from
\*     the authoritative L2 state after an explicit invalidation or update.
\*  2. NoRevokedEntryServedFromL1: Neither L1 nor L2 ever serves a revoked/invalidated key until
\*     a fresh write repopulates it.
\*  3. EpochMonotonic: Global cache_epoch stays within 1..MaxEpoch and never regresses.
\*  4. L1EpochNeverExceedsGlobal: No occupied L1 cache slot ever carries an epoch > cacheEpoch.
\*  5. RevokedKeyAbsentFromL2: Once invalidated, a key is absent from L2 until a fresh Put.

EXTENDS Naturals

CONSTANTS Keys, Vals, MaxEpoch, MaxTime

\* anchor cacheEpoch: kboot_realtime.k:1288-1295@ab5ffc6
\* anchor l1Occ: kboot_realtime.k:1280-1286@ab5ffc6
\* anchor l1Val: kboot_realtime.k:1301-1311@ab5ffc6
\* anchor l1Epoch: kboot_realtime.k:1301-1311@ab5ffc6
\* anchor l1Exp: kboot_realtime.k:1301-1311@ab5ffc6
\* anchor l2Val: kboot_realtime.k:1314-1363@ab5ffc6
\* anchor now: model-only — logical millisecond clock for L1 TTL expiration
\* anchor revoked: model-only — tracks keys invalidated via layered_cache_invalidate
\* anchor staleServe: model-only — safety latch set if a hit ever serves a value != L2 truth
\* anchor revokedServe: model-only — safety latch set if a revoked key is ever served as a hit
VARIABLES cacheEpoch, now, l1Occ, l1Val, l1Epoch, l1Exp, l2Val,
          revoked, staleServe, revokedServe

vars == <<cacheEpoch, now, l1Occ, l1Val, l1Epoch, l1Exp, l2Val,
          revoked, staleServe, revokedServe>>

Init ==
    /\ cacheEpoch = 1
    /\ now = 0
    /\ l1Occ = [k \in Keys |-> FALSE]
    /\ l1Val = [k \in Keys |-> "NONE"]
    /\ l1Epoch = [k \in Keys |-> 0]
    /\ l1Exp = [k \in Keys |-> 0]
    /\ l2Val = [k \in Keys |-> "NONE"]
    /\ revoked = [k \in Keys |-> FALSE]
    /\ staleServe = FALSE
    /\ revokedServe = FALSE

\* anchor Put: kboot_realtime.k:1314-1325@ab5ffc6
Put(k, v) ==
    /\ l2Val' = [l2Val EXCEPT ![k] = v]
    /\ l1Occ' = [l1Occ EXCEPT ![k] = TRUE]
    /\ l1Val' = [l1Val EXCEPT ![k] = v]
    /\ l1Epoch' = [l1Epoch EXCEPT ![k] = cacheEpoch]
    /\ l1Exp' = [l1Exp EXCEPT ![k] = now + 1]
    /\ revoked' = [revoked EXCEPT ![k] = FALSE]
    /\ UNCHANGED <<cacheEpoch, now, staleServe, revokedServe>>

\* anchor ReadL1Hit: kboot_realtime.k:1328-1340@ab5ffc6
ReadL1Hit(k) ==
    /\ l1Occ[k] = TRUE
    /\ l1Epoch[k] = cacheEpoch
    /\ l1Exp[k] > now
    /\ staleServe' = (staleServe \/ (l1Val[k] # l2Val[k]))
    /\ revokedServe' = (revokedServe \/ revoked[k])
    /\ UNCHANGED <<cacheEpoch, now, l1Occ, l1Val, l1Epoch, l1Exp, l2Val, revoked>>

\* anchor ReadL1EvictStale: kboot_realtime.k:1342-1345@ab5ffc6
ReadL1EvictStale(k) ==
    /\ l1Occ[k] = TRUE
    /\ (l1Epoch[k] # cacheEpoch \/ l1Exp[k] <= now)
    /\ l1Occ' = [l1Occ EXCEPT ![k] = FALSE]
    /\ l1Val' = [l1Val EXCEPT ![k] = "NONE"]
    /\ l1Epoch' = [l1Epoch EXCEPT ![k] = 0]
    /\ l1Exp' = [l1Exp EXCEPT ![k] = 0]
    /\ UNCHANGED <<cacheEpoch, now, l2Val, revoked, staleServe, revokedServe>>

\* anchor ReadL2Fill: kboot_realtime.k:1346-1360@ab5ffc6
ReadL2Fill(k) ==
    /\ l1Occ[k] = FALSE
    /\ l2Val[k] # "NONE"
    /\ l1Occ' = [l1Occ EXCEPT ![k] = TRUE]
    /\ l1Val' = [l1Val EXCEPT ![k] = l2Val[k]]
    /\ l1Epoch' = [l1Epoch EXCEPT ![k] = cacheEpoch]
    /\ l1Exp' = [l1Exp EXCEPT ![k] = now + 1]
    /\ revokedServe' = (revokedServe \/ revoked[k])
    /\ UNCHANGED <<cacheEpoch, now, l2Val, revoked, staleServe>>

\* anchor InvalidateKey: kboot_realtime.k:1365-1384@ab5ffc6
InvalidateKey(k) ==
    /\ l1Occ' = [l1Occ EXCEPT ![k] = FALSE]
    /\ l1Val' = [l1Val EXCEPT ![k] = "NONE"]
    /\ l1Epoch' = [l1Epoch EXCEPT ![k] = 0]
    /\ l1Exp' = [l1Exp EXCEPT ![k] = 0]
    /\ l2Val' = [l2Val EXCEPT ![k] = "NONE"]
    /\ revoked' = [revoked EXCEPT ![k] = TRUE]
    /\ UNCHANGED <<cacheEpoch, now, staleServe, revokedServe>>

\* anchor BumpEpoch: kboot_realtime.k:1387-1391@ab5ffc6
BumpEpoch ==
    /\ cacheEpoch < MaxEpoch
    /\ cacheEpoch' = cacheEpoch + 1
    /\ UNCHANGED <<now, l1Occ, l1Val, l1Epoch, l1Exp, l2Val, revoked, staleServe, revokedServe>>

\* anchor RemoteInvalidateBump: kboot_realtime.k:1387-1391@ab5ffc6
RemoteInvalidateBump(k) ==
    /\ cacheEpoch < MaxEpoch
    /\ l2Val' = [l2Val EXCEPT ![k] = "NONE"]
    /\ revoked' = [revoked EXCEPT ![k] = TRUE]
    /\ cacheEpoch' = cacheEpoch + 1
    /\ UNCHANGED <<now, l1Occ, l1Val, l1Epoch, l1Exp, staleServe, revokedServe>>

\* anchor Tick: model-only — advances logical millisecond clock past L1 TTL
Tick ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ UNCHANGED <<cacheEpoch, l1Occ, l1Val, l1Epoch, l1Exp, l2Val, revoked, staleServe, revokedServe>>

Next ==
    \/ \E k \in Keys, v \in Vals : Put(k, v)
    \/ \E k \in Keys : ReadL1Hit(k)
    \/ \E k \in Keys : ReadL1EvictStale(k)
    \/ \E k \in Keys : ReadL2Fill(k)
    \/ \E k \in Keys : InvalidateKey(k)
    \/ \E k \in Keys : RemoteInvalidateBump(k)
    \/ BumpEpoch
    \/ Tick

Spec == Init /\ [][Next]_vars

NoStaleReadAfterInvalidate == ~staleServe

NoRevokedEntryServedFromL1 == ~revokedServe

EpochMonotonic ==
    /\ cacheEpoch >= 1
    /\ cacheEpoch <= MaxEpoch

L1EpochNeverExceedsGlobal ==
    \A k \in Keys : l1Occ[k] => l1Epoch[k] <= cacheEpoch

RevokedKeyAbsentFromL2 ==
    \A k \in Keys : revoked[k] => l2Val[k] = "NONE"

====

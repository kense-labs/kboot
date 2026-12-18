---- MODULE IdempotencyInbox ----
\* sync: 0be9670
\* Promises:
\*  1. AtMostOneSideEffect: Concurrent multi-process requests with the same Idempotency-Key execute at most one side effect.
\*  2. PayloadHashConflictRejected: Reusing an Idempotency-Key with a mismatched request_hash never owns, executes, or replays.
\*  3. ReplayMatchesOriginal: Every replayed response returns the exact cached result produced by the winning owner.
\*  4. NoPhantomComplete: Key status reaches completed only after the side effect has actually executed.
\*  5. ReclaimPreservesExclusivity: Lease reclamation and abort-tombstone reclaim bump rowEpoch monotonically and fence stale owners.
\*  6. EpochNeverResets: Once a key row is created (including aborted tombstones), rowEpoch is strictly >= 1 (no ABA reuse).

EXTENDS Naturals, FiniteSets

CONSTANTS Workers

\* anchor rowHash: kboot_mesh.k:51@0be9670
\* anchor rowStatus: kboot_mesh.k:52@0be9670
\* anchor cachedResult: kboot_mesh.k:53@0be9670
\* anchor rowEpoch: model-only — monotonic lease_epoch incremented on each reclamation (kboot_mesh.k Pass-2)
\* anchor leaseExpired: model-only — models lease_expires_at_ms <= now_ms expiration of an in_progress row
\* anchor sideEffectCount: model-only — counts actual irreversible side effects executed across all processes
\* anchor winner: model-only — current epoch owner of the in_progress row
\* anchor workerState: model-only — per-worker lifecycle (idle | owned | executed | replayed | rejected_conflict | rejected_inprog | stale_rejected | crashed)
\* anchor workerEpoch: model-only — lease_epoch token captured by each worker on acquire/reclaim
\* anchor workerReqHash: model-only — hash of payload sent by each worker (h1 or h2)
\* anchor workerResp: model-only — response observed by each worker
VARIABLES rowHash, rowStatus, cachedResult, rowEpoch, leaseExpired, sideEffectCount, winner,
          workerState, workerEpoch, workerReqHash, workerResp

vars == <<rowHash, rowStatus, cachedResult, rowEpoch, leaseExpired, sideEffectCount, winner,
          workerState, workerEpoch, workerReqHash, workerResp>>

Init ==
    /\ rowHash = "none"
    /\ rowStatus = "absent"
    /\ cachedResult = "none"
    /\ rowEpoch = 0
    /\ leaseExpired = FALSE
    /\ sideEffectCount = 0
    /\ winner = "none"
    /\ workerState = [w \in Workers |-> "idle"]
    /\ workerEpoch = [w \in Workers |-> 0]
    /\ workerReqHash = [w \in Workers |-> "none"]
    /\ workerResp = [w \in Workers |-> "none"]

\* anchor BeginSameHash: kboot_mesh.k:269-319@0be9670
BeginSameHash(w) ==
    /\ workerState[w] = "idle"
    /\ ~(rowStatus = "in_progress" /\ leaseExpired)
    /\ workerReqHash' = [workerReqHash EXCEPT ![w] = "h1"]
    /\ IF rowStatus \in {"absent", "aborted"}
       THEN /\ rowHash' = "h1"
            /\ rowStatus' = "in_progress"
            /\ rowEpoch' = rowEpoch + 1
            /\ leaseExpired' = FALSE
            /\ winner' = w
            /\ workerState' = [workerState EXCEPT ![w] = "owned"]
            /\ workerEpoch' = [workerEpoch EXCEPT ![w] = rowEpoch + 1]
            /\ UNCHANGED <<cachedResult, workerResp>>
       ELSE IF rowHash # "h1"
            THEN /\ workerState' = [workerState EXCEPT ![w] = "rejected_conflict"]
                 /\ UNCHANGED <<rowHash, rowStatus, cachedResult, rowEpoch, leaseExpired, winner, workerEpoch, workerResp>>
            ELSE IF rowStatus = "completed"
                 THEN /\ workerState' = [workerState EXCEPT ![w] = "replayed"]
                      /\ workerResp' = [workerResp EXCEPT ![w] = cachedResult]
                      /\ UNCHANGED <<rowHash, rowStatus, cachedResult, rowEpoch, leaseExpired, winner, workerEpoch>>
                 ELSE /\ workerState' = [workerState EXCEPT ![w] = "rejected_inprog"]
                      /\ UNCHANGED <<rowHash, rowStatus, cachedResult, rowEpoch, leaseExpired, winner, workerEpoch, workerResp>>
    /\ UNCHANGED sideEffectCount

\* anchor BeginDifferentHash: kboot_mesh.k:269-319@0be9670
BeginDifferentHash(w) ==
    /\ workerState[w] = "idle"
    /\ rowStatus \in {"in_progress", "completed"}
    /\ rowHash # "h2"
    /\ workerReqHash' = [workerReqHash EXCEPT ![w] = "h2"]
    /\ workerState' = [workerState EXCEPT ![w] = "rejected_conflict"]
    /\ UNCHANGED <<rowHash, rowStatus, cachedResult, rowEpoch, leaseExpired, sideEffectCount,
                   winner, workerEpoch, workerResp>>

\* anchor ExecuteAndComplete: kboot_mesh.k:322-337@0be9670
ExecuteAndComplete(w) ==
    /\ workerState[w] = "owned"
    /\ IF rowStatus = "in_progress" /\ workerEpoch[w] = rowEpoch /\ ~leaseExpired
       THEN /\ sideEffectCount' = sideEffectCount + 1
            /\ rowStatus' = "completed"
            /\ cachedResult' = "ok_200"
            /\ workerState' = [workerState EXCEPT ![w] = "executed"]
            /\ workerResp' = [workerResp EXCEPT ![w] = "ok_200"]
            /\ UNCHANGED <<rowHash, rowEpoch, leaseExpired, winner, workerEpoch, workerReqHash>>
       ELSE /\ workerState' = [workerState EXCEPT ![w] = "stale_rejected"]
            /\ UNCHANGED <<rowHash, rowStatus, cachedResult, rowEpoch, leaseExpired, sideEffectCount,
                           winner, workerEpoch, workerReqHash, workerResp>>

\* anchor AbortBeforeSideEffect: kboot_mesh.k:340-348@0be9670
AbortBeforeSideEffect(w) ==
    /\ workerState[w] = "owned"
    /\ IF rowStatus = "in_progress" /\ workerEpoch[w] = rowEpoch /\ ~leaseExpired
       THEN /\ rowEpoch < Cardinality(Workers)
            /\ rowStatus' = "aborted"
            /\ rowHash' = "none"
            /\ winner' = "none"
            /\ workerState' = [workerState EXCEPT ![w] = "idle"]
            /\ workerEpoch' = [workerEpoch EXCEPT ![w] = 0]
            /\ workerReqHash' = [workerReqHash EXCEPT ![w] = "none"]
            /\ UNCHANGED <<cachedResult, rowEpoch, leaseExpired, sideEffectCount, workerResp>>
       ELSE /\ workerState' = [workerState EXCEPT ![w] = "stale_rejected"]
            /\ UNCHANGED <<rowHash, rowStatus, cachedResult, rowEpoch, leaseExpired, sideEffectCount,
                           winner, workerEpoch, workerReqHash, workerResp>>

\* anchor WorkerCrashWhileInProgress: model-only — winning process crashes before side effect while holding in_progress lease
WorkerCrashWhileInProgress(w) ==
    /\ workerState[w] = "owned"
    /\ rowStatus = "in_progress"
    /\ winner = w
    /\ ~leaseExpired
    /\ rowEpoch < Cardinality(Workers) + 1
    /\ \E w2 \in Workers : w2 # w /\ workerState[w2] \in {"idle", "rejected_inprog"}
    /\ workerState' = [workerState EXCEPT ![w] = "crashed"]
    /\ UNCHANGED <<rowHash, rowStatus, cachedResult, rowEpoch, leaseExpired, sideEffectCount, winner,
                   workerEpoch, workerReqHash, workerResp>>

\* anchor LeaseExpire: model-only — in_progress lease TTL expires (either crashed or slow/GC-paused owner)
LeaseExpire ==
    /\ rowStatus = "in_progress"
    /\ ~leaseExpired
    /\ rowEpoch < Cardinality(Workers) + 1
    /\ \E w2 \in Workers : w2 # winner /\ workerState[w2] \in {"idle", "rejected_inprog"}
    /\ leaseExpired' = TRUE
    /\ UNCHANGED <<rowHash, rowStatus, cachedResult, rowEpoch, sideEffectCount, winner,
                   workerState, workerEpoch, workerReqHash, workerResp>>

\* anchor LeaseExpireAndReclaim: kboot_mesh.k:269-319@0be9670
LeaseExpireAndReclaim(w) ==
    /\ workerState[w] \in {"idle", "rejected_inprog"}
    /\ rowStatus = "in_progress"
    /\ leaseExpired
    /\ rowHash' = "h1"
    /\ rowEpoch' = rowEpoch + 1
    /\ leaseExpired' = FALSE
    /\ winner' = w
    /\ workerState' = [workerState EXCEPT ![w] = "owned"]
    /\ workerEpoch' = [workerEpoch EXCEPT ![w] = rowEpoch + 1]
    /\ workerReqHash' = [workerReqHash EXCEPT ![w] = "h1"]
    /\ UNCHANGED <<rowStatus, cachedResult, sideEffectCount, workerResp>>

\* anchor Done: model-only — absorbing state once all workers settled
Done ==
    /\ \A w \in Workers : workerState[w] \in {"executed", "replayed", "rejected_conflict", "rejected_inprog", "stale_rejected", "crashed"}
    /\ ~(rowStatus = "in_progress" /\ workerState[winner] = "crashed" /\ \E w \in Workers : workerState[w] = "rejected_inprog")
    /\ UNCHANGED vars

Next ==
    \/ \E w \in Workers : BeginSameHash(w)
    \/ \E w \in Workers : BeginDifferentHash(w)
    \/ \E w \in Workers : ExecuteAndComplete(w)
    \/ \E w \in Workers : AbortBeforeSideEffect(w)
    \/ \E w \in Workers : WorkerCrashWhileInProgress(w)
    \/ LeaseExpire
    \/ \E w \in Workers : LeaseExpireAndReclaim(w)
    \/ Done

Spec == Init /\ [][Next]_vars

AtMostOneSideEffect == sideEffectCount <= 1
PayloadHashConflictRejected ==
    \A w \in Workers : (workerReqHash[w] = "h2" /\ rowHash = "h1") =>
        workerState[w] \notin {"owned", "executed", "replayed"}
ReplayMatchesOriginal ==
    \A w \in Workers : (workerState[w] = "replayed") =>
        (workerResp[w] = cachedResult /\ cachedResult = "ok_200")
NoPhantomComplete == (rowStatus = "completed") => (sideEffectCount = 1)
ReclaimPreservesExclusivity ==
    (rowStatus = "in_progress") =>
        /\ winner \in Workers
        /\ rowEpoch >= 1
        /\ workerEpoch[winner] = rowEpoch
        /\ \A w \in Workers : (workerState[w] = "owned" /\ workerEpoch[w] = rowEpoch) => w = winner
EpochNeverResets == (rowStatus # "absent") => (rowEpoch >= 1)
====

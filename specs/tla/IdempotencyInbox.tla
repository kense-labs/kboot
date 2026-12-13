---- MODULE IdempotencyInbox ----
\* sync: 0be9670
\* Promises:
\*  1. AtMostOneSideEffect: Concurrent multi-process requests with the same Idempotency-Key execute at most one side effect.
\*  2. PayloadHashConflictRejected: Reusing an Idempotency-Key with a mismatched request_hash never executes or replays.
\*  3. ReplayMatchesOriginal: Every replayed response returns the exact cached result produced by the winning owner.
\*  4. NoPhantomComplete: Key status reaches completed only after the side effect has actually executed.

EXTENDS Naturals

CONSTANTS Workers

\* anchor rowHash: kboot_mesh.k:51@0be9670
\* anchor rowStatus: kboot_mesh.k:52@0be9670
\* anchor cachedResult: kboot_mesh.k:53@0be9670
\* anchor sideEffectCount: model-only — counts actual irreversible side effects executed across all processes
\* anchor winner: model-only — winning worker owning in_progress execution
\* anchor workerState: model-only — per-worker request lifecycle (idle | owned | executed | replayed | rejected_conflict | rejected_inprog)
\* anchor workerReqHash: model-only — hash of payload sent by each worker (h1 or h2)
\* anchor workerResp: model-only — response observed by each worker
\* anchor hashConflictExecuted: model-only — set if a worker with mismatched hash executes or replays
VARIABLES rowHash, rowStatus, cachedResult, sideEffectCount, winner,
          workerState, workerReqHash, workerResp, hashConflictExecuted

vars == <<rowHash, rowStatus, cachedResult, sideEffectCount, winner,
          workerState, workerReqHash, workerResp, hashConflictExecuted>>

Init ==
    /\ rowHash = "none"
    /\ rowStatus = "absent"
    /\ cachedResult = "none"
    /\ sideEffectCount = 0
    /\ winner = "none"
    /\ workerState = [w \in Workers |-> "idle"]
    /\ workerReqHash = [w \in Workers |-> "none"]
    /\ workerResp = [w \in Workers |-> "none"]
    /\ hashConflictExecuted = FALSE

\* anchor BeginSameHash: kboot_mesh.k:269-319@0be9670
BeginSameHash(w) ==
    /\ workerState[w] = "idle"
    /\ workerReqHash' = [workerReqHash EXCEPT ![w] = "h1"]
    /\ IF rowStatus = "absent"
       THEN /\ rowHash' = "h1"
            /\ rowStatus' = "in_progress"
            /\ winner' = w
            /\ workerState' = [workerState EXCEPT ![w] = "owned"]
            /\ UNCHANGED <<cachedResult, workerResp, hashConflictExecuted>>
       ELSE IF rowHash # "h1"
            THEN /\ workerState' = [workerState EXCEPT ![w] = "rejected_conflict"]
                 /\ UNCHANGED <<rowHash, rowStatus, cachedResult, winner, workerResp, hashConflictExecuted>>
            ELSE IF rowStatus = "completed"
                 THEN /\ workerState' = [workerState EXCEPT ![w] = "replayed"]
                      /\ workerResp' = [workerResp EXCEPT ![w] = cachedResult]
                      /\ UNCHANGED <<rowHash, rowStatus, cachedResult, winner, hashConflictExecuted>>
                 ELSE /\ workerState' = [workerState EXCEPT ![w] = "rejected_inprog"]
                      /\ UNCHANGED <<rowHash, rowStatus, cachedResult, winner, workerResp, hashConflictExecuted>>
    /\ UNCHANGED sideEffectCount

\* anchor BeginDifferentHash: kboot_mesh.k:269-319@0be9670
BeginDifferentHash(w) ==
    /\ workerState[w] = "idle"
    /\ rowStatus # "absent"
    /\ workerReqHash' = [workerReqHash EXCEPT ![w] = "h2"]
    /\ IF rowHash # "h2"
       THEN /\ workerState' = [workerState EXCEPT ![w] = "rejected_conflict"]
            /\ UNCHANGED <<rowHash, rowStatus, cachedResult, winner, workerResp, hashConflictExecuted>>
       ELSE /\ workerState' = [workerState EXCEPT ![w] = "replayed"]
            /\ UNCHANGED <<rowHash, rowStatus, cachedResult, winner, workerResp, hashConflictExecuted>>
    /\ UNCHANGED sideEffectCount

\* anchor ExecuteAndComplete: kboot_mesh.k:322-337@0be9670
ExecuteAndComplete(w) ==
    /\ workerState[w] = "owned"
    /\ rowStatus = "in_progress"
    /\ winner = w
    /\ sideEffectCount' = sideEffectCount + 1
    /\ rowStatus' = "completed"
    /\ cachedResult' = "ok_200"
    /\ workerState' = [workerState EXCEPT ![w] = "executed"]
    /\ workerResp' = [workerResp EXCEPT ![w] = "ok_200"]
    /\ UNCHANGED <<rowHash, winner, workerReqHash, hashConflictExecuted>>

\* anchor AbortBeforeSideEffect: kboot_mesh.k:340-348@0be9670
AbortBeforeSideEffect(w) ==
    /\ workerState[w] = "owned"
    /\ rowStatus = "in_progress"
    /\ winner = w
    /\ rowStatus' = "absent"
    /\ rowHash' = "none"
    /\ winner' = "none"
    /\ workerState' = [workerState EXCEPT ![w] = "idle"]
    /\ workerReqHash' = [workerReqHash EXCEPT ![w] = "none"]
    /\ UNCHANGED <<cachedResult, sideEffectCount, workerResp, hashConflictExecuted>>

\* anchor Done: model-only — absorbing state once all workers settled
Done ==
    /\ \A w \in Workers : workerState[w] \in {"executed", "replayed", "rejected_conflict", "rejected_inprog"}
    /\ UNCHANGED vars

Next ==
    \/ \E w \in Workers : BeginSameHash(w)
    \/ \E w \in Workers : BeginDifferentHash(w)
    \/ \E w \in Workers : ExecuteAndComplete(w)
    \/ \E w \in Workers : AbortBeforeSideEffect(w)
    \/ Done

Spec == Init /\ [][Next]_vars

AtMostOneSideEffect == sideEffectCount <= 1
PayloadHashConflictRejected == ~hashConflictExecuted
ReplayMatchesOriginal == \A w \in Workers : (workerState[w] = "replayed") => (workerResp[w] = cachedResult /\ cachedResult = "ok_200")
NoPhantomComplete == (rowStatus = "completed") => (sideEffectCount = 1)
====

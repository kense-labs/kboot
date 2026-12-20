---- MODULE AsyncJobLeaseCancel ----
\* sync: fc8de8b
\* Promises:
\*  1. CompletedAtMostOnce: Lease-epoch fencing guarantees a job can be completed at most
\*     once across concurrent async workers, timeout reclaims, and mid-await cancellations.
\*  2. CancelledLeaseNeverStranded: Once all workers finish or unwind via `using var lease`
\*     (`JobLeaseGuard::dispose`), the job is never left stranded in `running`.
\*  3. ActiveGuardMatchesInFlight: No idle or finished worker holds an active JobLeaseGuard.
\*  4. DisposeAtMostOnce: `JobLeaseGuard::dispose()` is strictly idempotent (runs at most once).

EXTENDS Naturals

CONSTANTS Workers, MaxRetries

\* anchor jobStatus: kboot_queue.k:1004-1053@fc8de8b
\* anchor leaseEpoch: kboot_queue.k:966-983@fc8de8b
\* anchor attempts: kboot_queue.k:966-983@fc8de8b
\* anchor wState: model-only — async worker lifecycle across claim, await, and cancel unwind
\* anchor wEpoch: kboot_queue.k:1004-1025@fc8de8b
\* anchor wActive: kboot_queue.k:966-983@fc8de8b
\* anchor wDisposeCnt: kboot_queue.k:1047-1053@fc8de8b
\* anchor completedCount: model-only — count of committed job completions
VARIABLES jobStatus, leaseEpoch, attempts,
          wState, wEpoch, wActive, wDisposeCnt, completedCount

vars == <<jobStatus, leaseEpoch, attempts,
          wState, wEpoch, wActive, wDisposeCnt, completedCount>>

Init ==
    /\ jobStatus = "pending"
    /\ leaseEpoch = 0
    /\ attempts = 0
    /\ wState = [w \in Workers |-> "idle"]
    /\ wEpoch = [w \in Workers |-> 0]
    /\ wActive = [w \in Workers |-> FALSE]
    /\ wDisposeCnt = [w \in Workers |-> 0]
    /\ completedCount = 0

\* anchor ClaimJob: kboot_queue.k:1004-1025@fc8de8b
ClaimJob(w) ==
    /\ jobStatus = "pending"
    /\ wState[w] = "idle"
    /\ attempts < MaxRetries
    /\ jobStatus' = "running"
    /\ leaseEpoch' = leaseEpoch + 1
    /\ attempts' = attempts + 1
    /\ wState' = [wState EXCEPT ![w] = "claimed"]
    /\ wEpoch' = [wEpoch EXCEPT ![w] = leaseEpoch + 1]
    /\ wActive' = [wActive EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<wDisposeCnt, completedCount>>

\* anchor AwaitWork: kboot_queue.k:1059-1079@fc8de8b
AwaitWork(w) ==
    /\ wState[w] = "claimed"
    /\ wState' = [wState EXCEPT ![w] = "awaiting"]
    /\ UNCHANGED <<jobStatus, leaseEpoch, attempts, wEpoch, wActive, wDisposeCnt, completedCount>>

\* anchor CompleteLease: kboot_queue.k:1027-1037@fc8de8b
CompleteLease(w) ==
    /\ wState[w] = "awaiting"
    /\ wActive[w]
    /\ jobStatus = "running" /\ wEpoch[w] = leaseEpoch
    /\ jobStatus' = "completed"
    /\ completedCount' = completedCount + 1
    /\ wActive' = [wActive EXCEPT ![w] = FALSE]
    /\ wState' = [wState EXCEPT ![w] = "done"]
    /\ UNCHANGED <<leaseEpoch, attempts, wEpoch, wDisposeCnt>>

\* anchor CancelMidAwait: model-only — `tasks::timeout` or shutdown cancels async worker mid-await
CancelMidAwait(w) ==
    /\ wState[w] \in {"claimed", "awaiting"}
    /\ wState' = [wState EXCEPT ![w] = "cancelling"]
    /\ UNCHANGED <<jobStatus, leaseEpoch, attempts, wEpoch, wActive, wDisposeCnt, completedCount>>

\* anchor DisposeOnCancel: kboot_queue.k:1047-1053@fc8de8b
DisposeOnCancel(w) ==
    /\ wState[w] = "cancelling"
    /\ wActive[w]
    /\ jobStatus = "running"
    /\ wEpoch[w] = leaseEpoch
    /\ jobStatus' = IF attempts >= MaxRetries THEN "dead" ELSE "pending"
    /\ wActive' = [wActive EXCEPT ![w] = FALSE]
    /\ wDisposeCnt' = [wDisposeCnt EXCEPT ![w] = wDisposeCnt[w] + 1]
    /\ wState' = [wState EXCEPT ![w] = "done"]
    /\ UNCHANGED <<leaseEpoch, attempts, wEpoch, completedCount>>

\* anchor LeaseTimeoutReclaim: model-only — maintenance sweep reclaims expired lease while slow worker still runs
LeaseTimeoutReclaim ==
    /\ jobStatus = "running"
    /\ attempts < MaxRetries
    /\ \E w \in Workers : wState[w] \in {"claimed", "awaiting"} /\ wEpoch[w] = leaseEpoch
    /\ jobStatus' = "pending"
    /\ UNCHANGED <<leaseEpoch, attempts, wState, wEpoch, wActive, wDisposeCnt, completedCount>>

\* anchor StaleFencedReject: kboot_queue.k:1027-1053@fc8de8b
StaleFencedReject(w) ==
    /\ wState[w] \in {"awaiting", "cancelling"}
    /\ wActive[w]
    /\ (jobStatus # "running" \/ wEpoch[w] # leaseEpoch)
    /\ wActive' = [wActive EXCEPT ![w] = FALSE]
    /\ wDisposeCnt' = IF wState[w] = "cancelling"
                      THEN [wDisposeCnt EXCEPT ![w] = wDisposeCnt[w] + 1]
                      ELSE wDisposeCnt
    /\ wState' = [wState EXCEPT ![w] = "done"]
    /\ UNCHANGED <<jobStatus, leaseEpoch, attempts, wEpoch, completedCount>>

\* anchor Done: model-only — absorbing state once job is terminal or all workers drained
Done ==
    /\ \A w \in Workers : wState[w] \notin {"claimed", "awaiting", "cancelling"}
    /\ (jobStatus \in {"completed", "dead"} \/ \A w \in Workers : wState[w] = "done")
    /\ UNCHANGED vars

Next ==
    \/ \E w \in Workers :
        \/ ClaimJob(w)
        \/ AwaitWork(w)
        \/ CompleteLease(w)
        \/ CancelMidAwait(w)
        \/ DisposeOnCancel(w)
        \/ StaleFencedReject(w)
    \/ LeaseTimeoutReclaim
    \/ Done

Spec == Init /\ [][Next]_vars

CompletedAtMostOnce ==
    completedCount <= 1

CancelledLeaseNeverStranded ==
    (\A w \in Workers : wState[w] \notin {"claimed", "awaiting", "cancelling"}) =>
        jobStatus # "running"

ActiveGuardMatchesInFlight ==
    \A w \in Workers : wState[w] \in {"idle", "done"} => ~wActive[w]

DisposeAtMostOnce ==
    \A w \in Workers : wDisposeCnt[w] <= 1

====

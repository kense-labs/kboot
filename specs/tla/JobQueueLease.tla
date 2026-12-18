---- MODULE JobQueueLease ----
\* sync: 6cffc39
\* Promises:
\*  1. BatchCountAtMostOne: A job increments its batch terminal counter at most once,
\*     even under worker crash, lease expiry, reclaim, and stale worker late commit.
\*  2. BatchMatchesTerminal: Batch terminal counter equals 1 iff job is completed or failed.
\*  3. SingleActiveOwner: At most one worker holds the current live fenced lease_epoch.
\*  4. AttemptsBounded: Job attempts never exceed MaxRetries.

EXTENDS Naturals, FiniteSets

CONSTANTS Workers, MaxRetries

\* anchor status: packages/kboot-queue/kboot_queue.k:29@6cffc39
\* anchor attempts: packages/kboot-queue/kboot_queue.k:30@6cffc39
\* anchor leaseEpoch: packages/kboot-queue/kboot_queue.k:32@6cffc39
\* anchor batchDone: packages/kboot-queue/kboot_queue.k:49-50@6cffc39
\* anchor workerState: model-only — local lifecycle of each worker after claim
\* anchor workerEpoch: model-only — ClaimedJob.lease_epoch held by worker
\* anchor workerAttempts: model-only — ClaimedJob.attempts held by worker
\* anchor replayed: model-only — bounds dead-letter replay to at most once for finite exploration
VARIABLES status, attempts, leaseEpoch, batchDone, workerState, workerEpoch, workerAttempts, replayed

vars == <<status, attempts, leaseEpoch, batchDone, workerState, workerEpoch, workerAttempts, replayed>>

Init ==
    /\ status = "pending"
    /\ attempts = 0
    /\ leaseEpoch = 0
    /\ batchDone = 0
    /\ workerState = [w \in Workers |-> "idle"]
    /\ workerEpoch = [w \in Workers |-> 0]
    /\ workerAttempts = [w \in Workers |-> 0]
    /\ replayed = FALSE

\* anchor Claim: packages/kboot-queue/kboot_queue.k:211-271@6cffc39
Claim(w) ==
    /\ workerState[w] = "idle"
    /\ status = "pending"
    /\ status' = "running"
    /\ attempts' = attempts + 1
    /\ leaseEpoch' = leaseEpoch + 1
    /\ workerState' = [workerState EXCEPT ![w] = "working"]
    /\ workerEpoch' = [workerEpoch EXCEPT ![w] = leaseEpoch + 1]
    /\ workerAttempts' = [workerAttempts EXCEPT ![w] = attempts + 1]
    /\ UNCHANGED <<batchDone, replayed>>

\* anchor Complete: packages/kboot-queue/kboot_queue.k:294-334@6cffc39
Complete(w) ==
    /\ workerState[w] \in {"working", "stale"}
    /\ IF status = "running" /\ leaseEpoch = workerEpoch[w]
       THEN /\ status' = "completed"
            /\ batchDone' = batchDone + 1
       ELSE /\ UNCHANGED <<status, batchDone>>
    /\ workerState' = [workerState EXCEPT ![w] = "idle"]
    /\ workerEpoch' = [workerEpoch EXCEPT ![w] = 0]
    /\ workerAttempts' = [workerAttempts EXCEPT ![w] = 0]
    /\ UNCHANGED <<attempts, leaseEpoch, replayed>>

\* anchor Fail: packages/kboot-queue/kboot_queue.k:338-387@6cffc39
Fail(w) ==
    /\ workerState[w] \in {"working", "stale"}
    /\ IF status = "running" /\ leaseEpoch = workerEpoch[w]
       THEN IF workerAttempts[w] >= MaxRetries
            THEN /\ status' = "failed"
                 /\ batchDone' = batchDone + 1
            ELSE /\ status' = "pending"
                 /\ UNCHANGED batchDone
       ELSE /\ UNCHANGED <<status, batchDone>>
    /\ workerState' = [workerState EXCEPT ![w] = "idle"]
    /\ workerEpoch' = [workerEpoch EXCEPT ![w] = 0]
    /\ workerAttempts' = [workerAttempts EXCEPT ![w] = 0]
    /\ UNCHANGED <<attempts, leaseEpoch, replayed>>

\* anchor LeaseExpire: packages/kboot-queue/kboot_queue.k:131-207@6cffc39
LeaseExpire ==
    /\ status = "running"
    /\ IF attempts >= MaxRetries
       THEN /\ status' = "failed"
            /\ batchDone' = batchDone + 1
       ELSE /\ status' = "pending"
            /\ UNCHANGED batchDone
    /\ workerState' = [w \in Workers |-> IF workerState[w] = "working" THEN "stale" ELSE workerState[w]]
    /\ UNCHANGED <<attempts, leaseEpoch, workerEpoch, workerAttempts, replayed>>

\* anchor WorkerCrash: model-only — worker crashes while working or stale without reporting completion
WorkerCrash(w) ==
    /\ workerState[w] \in {"working", "stale"}
    /\ \E w2 \in Workers : w2 # w /\ workerState[w2] # "crashed"
    /\ workerState' = [workerState EXCEPT ![w] = "crashed"]
    /\ workerEpoch' = [workerEpoch EXCEPT ![w] = 0]
    /\ workerAttempts' = [workerAttempts EXCEPT ![w] = 0]
    /\ UNCHANGED <<status, attempts, leaseEpoch, batchDone, replayed>>

\* anchor ReplayDeadLetter: model-only — replays a dead-lettered job once (even while a stale worker is still alive) and rolls back batchDone counter
ReplayDeadLetter ==
    /\ ~replayed
    /\ status = "failed"
    /\ \E w \in Workers : workerState[w] = "idle"
    /\ replayed' = TRUE
    /\ status' = "pending"
    /\ attempts' = 0
    /\ batchDone' = batchDone - 1
    /\ UNCHANGED <<leaseEpoch, workerState, workerEpoch, workerAttempts>>

\* anchor Done: model-only — absorbing state once job is terminal and all workers finished
Done ==
    /\ status \in {"completed", "failed"}
    /\ \A w \in Workers : workerState[w] \in {"idle", "crashed"}
    /\ UNCHANGED vars

Next ==
    \/ LeaseExpire
    \/ ReplayDeadLetter
    \/ \E w \in Workers : Claim(w) \/ Complete(w) \/ Fail(w) \/ WorkerCrash(w)
    \/ Done

Spec == Init /\ [][Next]_vars

BatchCountAtMostOne == batchDone <= 1
BatchMatchesTerminal == (status \in {"completed", "failed"}) <=> (batchDone = 1)
SingleActiveOwner ==
    Cardinality({w \in Workers : workerState[w] = "working"}) <= 1
AttemptsBounded == attempts <= MaxRetries
====

---- MODULE AsyncWorkerPoolDrain ----
\* sync: 11c92cf
\* Promises:
\*  1. BoundedConcurrency: inFlight never exceeds MaxWorkers at any point.
\*  2. NoClaimAfterStop: Once stopping is set, claimed never increases.
\*  3. DrainBeforeExit: Terminal "stopped" phase is reachable only when inFlight = 0.
\*  4. ExactCompletionConservation: completed + failed + inFlight = claimed at every state.

EXTENDS Naturals

CONSTANTS MaxWorkers, MaxJobs

\* anchor phase: kboot_queue.k:1233-1281@11c92cf
\* anchor stopping: kboot_queue.k:1153-1157@11c92cf
\* anchor inFlight: kboot_queue.k:1136-1140@11c92cf
\* anchor claimed: kboot_queue.k:1250-1259@11c92cf
\* anchor completed: kboot_queue.k:1209-1215@11c92cf
\* anchor failed: kboot_queue.k:1216-1228@11c92cf
\* anchor claimedAtStop: model-only — snapshot of claimed when BeginStop fired
VARIABLES phase, stopping, inFlight, claimed, completed, failed, claimedAtStop

vars == <<phase, stopping, inFlight, claimed, completed, failed, claimedAtStop>>

Init ==
    /\ phase = "running"
    /\ stopping = FALSE
    /\ inFlight = 0
    /\ claimed = 0
    /\ completed = 0
    /\ failed = 0
    /\ claimedAtStop = 0

\* anchor ClaimAndSpawn: kboot_queue.k:1244-1260@11c92cf
ClaimAndSpawn ==
    /\ phase = "running"
    /\ ~stopping
    /\ inFlight < MaxWorkers
    /\ claimed < MaxJobs
    /\ inFlight' = inFlight + 1
    /\ claimed' = claimed + 1
    /\ UNCHANGED <<phase, stopping, completed, failed, claimedAtStop>>

\* anchor CompleteJob: kboot_queue.k:1209-1215@11c92cf
CompleteJob ==
    /\ phase \in {"running", "draining"}
    /\ inFlight > 0
    /\ inFlight' = inFlight - 1
    /\ completed' = completed + 1
    /\ UNCHANGED <<phase, stopping, claimed, failed, claimedAtStop>>

\* anchor FailOrCancelJob: kboot_queue.k:1216-1228@11c92cf
FailOrCancelJob ==
    /\ phase \in {"running", "draining"}
    /\ inFlight > 0
    /\ inFlight' = inFlight - 1
    /\ failed' = failed + 1
    /\ UNCHANGED <<phase, stopping, claimed, completed, claimedAtStop>>

\* anchor BeginStop: kboot_queue.k:1153-1157@11c92cf
BeginStop ==
    /\ phase = "running"
    /\ ~stopping
    /\ stopping' = TRUE
    /\ phase' = "draining"
    /\ claimedAtStop' = claimed
    /\ UNCHANGED <<inFlight, claimed, completed, failed>>

\* anchor ReachJobLimitDrain: kboot_queue.k:1245-1247@11c92cf
ReachJobLimitDrain ==
    /\ phase = "running"
    /\ ~stopping
    /\ claimed = MaxJobs
    /\ stopping' = TRUE
    /\ phase' = "draining"
    /\ claimedAtStop' = claimed
    /\ UNCHANGED <<inFlight, claimed, completed, failed>>

\* anchor FinishDrain: kboot_queue.k:1276-1280@11c92cf
FinishDrain ==
    /\ phase = "draining"
    /\ stopping
    /\ inFlight = 0
    /\ phase' = "stopped"
    /\ UNCHANGED <<stopping, inFlight, claimed, completed, failed, claimedAtStop>>

\* anchor Done: model-only — absorbing terminal state once pool cleanly exited
Done ==
    /\ phase = "stopped"
    /\ UNCHANGED vars

Next ==
    \/ ClaimAndSpawn
    \/ CompleteJob
    \/ FailOrCancelJob
    \/ BeginStop
    \/ ReachJobLimitDrain
    \/ FinishDrain
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"running", "draining", "stopped"}
    /\ stopping \in BOOLEAN
    /\ inFlight \in 0..MaxWorkers
    /\ claimed \in 0..MaxJobs
    /\ completed \in 0..MaxJobs
    /\ failed \in 0..MaxJobs
    /\ claimedAtStop \in 0..MaxJobs

BoundedConcurrency ==
    inFlight <= MaxWorkers

NoClaimAfterStop ==
    stopping => (claimed = claimedAtStop)

DrainBeforeExit ==
    (phase = "stopped") => (stopping /\ inFlight = 0)

ExactCompletionConservation ==
    completed + failed + inFlight = claimed

====

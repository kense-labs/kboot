---- MODULE AsyncBulkheadIsolation ----
\* sync: a5bfc3d
\* Promises:
\*  1. BoundedInFlight: Active held permits never exceed MaxConcurrent.
\*  2. ExactPermitConservation: Atomic inFlight counter always equals the exact number of holding tasks.
\*  3. ExactWaiterConservation: Atomic waiters counter always equals the exact number of parked waiting tasks.
\*  4. NeverFreedWhileInUse: Backing memory is freed only when closed, inFlight = 0, and waiters = 0.
\*  5. SingleFreeOnly: Idempotent CAS free guard ensures ffi::free executes at most once.

EXTENDS Naturals, FiniteSets

CONSTANTS Tasks, MaxConcurrent

\* anchor inFlight: kboot_mesh.k:2071-2084@a5bfc3d
\* anchor waiters: kboot_mesh.k:2188-2226@a5bfc3d
\* anchor closed: kboot_mesh.k:2086-2106@a5bfc3d
\* anchor freeCount: kboot_mesh.k:2060-2069@a5bfc3d
\* anchor taskState: model-only — tracks per-task bulkhead lifecycle ("idle"|"waiting"|"holding"|"done")
VARIABLES inFlight, waiters, closed, freeCount, taskState

vars == <<inFlight, waiters, closed, freeCount, taskState>>

Init ==
    /\ inFlight = 0
    /\ waiters = 0
    /\ closed = FALSE
    /\ freeCount = 0
    /\ taskState = [t \in Tasks |-> "idle"]

\* anchor AcquireFast: kboot_mesh.k:2168-2182@a5bfc3d
AcquireFast(t) ==
    /\ ~closed
    /\ taskState[t] = "idle"
    /\ inFlight < MaxConcurrent
    /\ inFlight' = inFlight + 1
    /\ taskState' = [taskState EXCEPT ![t] = "holding"]
    /\ UNCHANGED <<waiters, closed, freeCount>>

\* anchor StartWait: kboot_mesh.k:2183-2189@a5bfc3d
StartWait(t) ==
    /\ ~closed
    /\ taskState[t] = "idle"
    /\ inFlight = MaxConcurrent
    /\ waiters' = waiters + 1
    /\ taskState' = [taskState EXCEPT ![t] = "waiting"]
    /\ UNCHANGED <<inFlight, closed, freeCount>>

\* anchor GrantWaiter: kboot_mesh.k:2219-2227@a5bfc3d
GrantWaiter(t) ==
    /\ ~closed
    /\ taskState[t] = "waiting"
    /\ inFlight < MaxConcurrent
    /\ inFlight' = inFlight + 1
    /\ waiters' = waiters - 1
    /\ taskState' = [taskState EXCEPT ![t] = "holding"]
    /\ UNCHANGED <<closed, freeCount>>

\* anchor CancelOrTimeoutWaiter: kboot_mesh.k:2192-2204@a5bfc3d
CancelOrTimeoutWaiter(t) ==
    /\ taskState[t] = "waiting"
    /\ waiters' = waiters - 1
    /\ taskState' = [taskState EXCEPT ![t] = "done"]
    /\ IF closed /\ inFlight = 0 /\ waiters = 1 /\ freeCount = 0
       THEN freeCount' = 1
       ELSE freeCount' = freeCount
    /\ UNCHANGED <<inFlight, closed>>

\* anchor ReleasePermit: kboot_mesh.k:2143-2161@a5bfc3d
ReleasePermit(t) ==
    /\ taskState[t] = "holding"
    /\ inFlight' = inFlight - 1
    /\ taskState' = [taskState EXCEPT ![t] = "done"]
    /\ IF closed /\ inFlight = 1 /\ waiters = 0 /\ freeCount = 0
       THEN freeCount' = 1
       ELSE freeCount' = freeCount
    /\ UNCHANGED <<waiters, closed>>

\* anchor CloseBulkhead: kboot_mesh.k:2094-2106@a5bfc3d
CloseBulkhead ==
    /\ ~closed
    /\ closed' = TRUE
    /\ IF inFlight = 0 /\ waiters = 0 /\ freeCount = 0
       THEN freeCount' = 1
       ELSE freeCount' = freeCount
    /\ UNCHANGED <<inFlight, waiters, taskState>>

\* anchor RejectAfterClose: kboot_mesh.k:2172-2176@a5bfc3d
RejectAfterClose(t) ==
    /\ closed
    /\ taskState[t] = "idle"
    /\ taskState' = [taskState EXCEPT ![t] = "done"]
    /\ UNCHANGED <<inFlight, waiters, closed, freeCount>>

\* anchor Done: model-only — terminal stuttering step once closed and fully drained
Done ==
    /\ closed
    /\ inFlight = 0
    /\ waiters = 0
    /\ \A t \in Tasks : taskState[t] = "done"
    /\ UNCHANGED vars

Next ==
    \/ \E t \in Tasks : AcquireFast(t)
    \/ \E t \in Tasks : StartWait(t)
    \/ \E t \in Tasks : GrantWaiter(t)
    \/ \E t \in Tasks : CancelOrTimeoutWaiter(t)
    \/ \E t \in Tasks : ReleasePermit(t)
    \/ \E t \in Tasks : RejectAfterClose(t)
    \/ CloseBulkhead
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ inFlight \in 0..MaxConcurrent
    /\ waiters \in 0..Cardinality(Tasks)
    /\ closed \in BOOLEAN
    /\ freeCount \in 0..1
    /\ taskState \in [Tasks -> {"idle", "waiting", "holding", "done"}]

BoundedInFlight == inFlight <= MaxConcurrent

ExactPermitConservation ==
    inFlight = Cardinality({t \in Tasks : taskState[t] = "holding"})

ExactWaiterConservation ==
    waiters = Cardinality({t \in Tasks : taskState[t] = "waiting"})

NeverFreedWhileInUse ==
    freeCount > 0 => (closed /\ inFlight = 0 /\ waiters = 0)

SingleFreeOnly == freeCount <= 1

====

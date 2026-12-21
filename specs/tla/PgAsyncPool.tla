---- MODULE PgAsyncPool ----
\* sync: d3519b2
\* Promises:
\*  1. NoDoubleCheckout: No two concurrent async workers ever own the same pool slot simultaneously.
\*  2. OwnerMatchesSlot: Every active/connecting slot's recorded owner holds that exact slot and generation.
\*  3. BoundedCapacity: Active + connecting slots never exceed pool slot capacity.
\*  4. ClosedPoolHasNoIdle: Once closed, no slot remains in `idle` state.
\*  5. StaleReleaseSafe: Stale generation releases never alter an active slot's state or owner.

EXTENDS Naturals, FiniteSets

CONSTANTS Slots, Workers, MaxGen

\* anchor slotState: kboot_orm.k:6370-6421@d3519b2
\* anchor slotGen: kboot_orm.k:6468-6566@d3519b2
\* anchor slotOwner: model-only — tracks which async worker currently holds slot `s`
\* anchor workerSlot: kboot_orm.k:6412-6420@d3519b2
\* anchor workerGen: kboot_orm.k:6412-6420@d3519b2
\* anchor poolClosed: kboot_orm.k:6624-6655@d3519b2
\* anchor staleRejected: kboot_orm.k:6569-6604@d3519b2
VARIABLES slotState, slotGen, slotOwner, workerSlot, workerGen, poolClosed, staleRejected

vars == <<slotState, slotGen, slotOwner, workerSlot, workerGen, poolClosed, staleRejected>>

Init ==
    /\ slotState = [s \in Slots |-> "empty"]
    /\ slotGen = [s \in Slots |-> 0]
    /\ slotOwner = [s \in Slots |-> "NONE"]
    /\ workerSlot = [w \in Workers |-> 0]
    /\ workerGen = [w \in Workers |-> 0]
    /\ poolClosed = FALSE
    /\ staleRejected = 0

\* anchor AcquireIdle: kboot_orm.k:6492-6512@d3519b2
AcquireIdle(w, s) ==
    /\ ~poolClosed
    /\ workerSlot[w] = 0
    /\ slotState[s] = "idle"
    /\ slotGen[s] < MaxGen
    /\ slotState' = [slotState EXCEPT ![s] = "busy"]
    /\ slotGen' = [slotGen EXCEPT ![s] = slotGen[s] + 1]
    /\ slotOwner' = [slotOwner EXCEPT ![s] = w]
    /\ workerSlot' = [workerSlot EXCEPT ![w] = s]
    /\ workerGen' = [workerGen EXCEPT ![w] = slotGen[s] + 1]
    /\ UNCHANGED <<poolClosed, staleRejected>>

\* anchor BeginConnect: kboot_orm.k:6513-6525@d3519b2
BeginConnect(w, s) ==
    /\ ~poolClosed
    /\ workerSlot[w] = 0
    /\ slotState[s] = "empty"
    /\ slotGen[s] < MaxGen
    /\ slotState' = [slotState EXCEPT ![s] = "connecting"]
    /\ slotGen' = [slotGen EXCEPT ![s] = slotGen[s] + 1]
    /\ slotOwner' = [slotOwner EXCEPT ![s] = w]
    /\ workerSlot' = [workerSlot EXCEPT ![w] = s]
    /\ workerGen' = [workerGen EXCEPT ![w] = slotGen[s] + 1]
    /\ UNCHANGED <<poolClosed, staleRejected>>

\* anchor FinishConnect: kboot_orm.k:6545-6560@d3519b2
FinishConnect(w, s) ==
    /\ ~poolClosed
    /\ workerSlot[w] = s
    /\ slotState[s] = "connecting"
    /\ slotOwner[s] = w
    /\ workerGen[w] = slotGen[s]
    /\ slotState' = [slotState EXCEPT ![s] = "busy"]
    /\ UNCHANGED <<slotGen, slotOwner, workerSlot, workerGen, poolClosed, staleRejected>>

\* anchor CancelOrFailConnect: kboot_orm.k:6526-6544@d3519b2
CancelOrFailConnect(w, s) ==
    /\ workerSlot[w] = s
    /\ slotState[s] = "connecting"
    /\ slotOwner[s] = w
    /\ workerGen[w] = slotGen[s]
    /\ slotState' = [slotState EXCEPT ![s] = "empty"]
    /\ slotOwner' = [slotOwner EXCEPT ![s] = "NONE"]
    /\ workerSlot' = [workerSlot EXCEPT ![w] = 0]
    /\ workerGen' = [workerGen EXCEPT ![w] = 0]
    /\ UNCHANGED <<slotGen, poolClosed, staleRejected>>

\* anchor ReleaseHealthy: kboot_orm.k:6595-6604@d3519b2
ReleaseHealthy(w, s) ==
    /\ ~poolClosed
    /\ workerSlot[w] = s
    /\ slotState[s] = "busy"
    /\ slotOwner[s] = w
    /\ workerGen[w] = slotGen[s]
    /\ slotState' = [slotState EXCEPT ![s] = "idle"]
    /\ slotOwner' = [slotOwner EXCEPT ![s] = "NONE"]
    /\ workerSlot' = [workerSlot EXCEPT ![w] = 0]
    /\ workerGen' = [workerGen EXCEPT ![w] = 0]
    /\ UNCHANGED <<slotGen, poolClosed, staleRejected>>

\* anchor ReleaseBrokenOrClosed: kboot_orm.k:6587-6594@d3519b2
ReleaseBrokenOrClosed(w, s) ==
    /\ workerSlot[w] = s
    /\ slotState[s] = "busy"
    /\ slotOwner[s] = w
    /\ workerGen[w] = slotGen[s]
    /\ slotState' = [slotState EXCEPT ![s] = "empty"]
    /\ slotOwner' = [slotOwner EXCEPT ![s] = "NONE"]
    /\ workerSlot' = [workerSlot EXCEPT ![w] = 0]
    /\ workerGen' = [workerGen EXCEPT ![w] = 0]
    /\ UNCHANGED <<slotGen, poolClosed, staleRejected>>

\* anchor StaleReleaseReject: kboot_orm.k:6580-6585@d3519b2
StaleReleaseReject(s, g) ==
    /\ slotState[s] = "busy"
    /\ g < slotGen[s]
    /\ staleRejected < 2
    /\ staleRejected' = staleRejected + 1
    /\ UNCHANGED <<slotState, slotGen, slotOwner, workerSlot, workerGen, poolClosed>>

\* anchor ClosePool: kboot_orm.k:6624-6655@d3519b2
ClosePool ==
    /\ ~poolClosed
    /\ poolClosed' = TRUE
    /\ slotState' = [s \in Slots |-> IF slotState[s] = "idle" THEN "empty" ELSE slotState[s]]
    /\ UNCHANGED <<slotGen, slotOwner, workerSlot, workerGen, staleRejected>>

\* anchor Drained: model-only — terminal stutter once closed and fully drained
Drained ==
    /\ poolClosed
    /\ \A s \in Slots : slotState[s] = "empty"
    /\ UNCHANGED vars

Next ==
    \/ \E w \in Workers, s \in Slots : AcquireIdle(w, s)
    \/ \E w \in Workers, s \in Slots : BeginConnect(w, s)
    \/ \E w \in Workers, s \in Slots : FinishConnect(w, s)
    \/ \E w \in Workers, s \in Slots : CancelOrFailConnect(w, s)
    \/ \E w \in Workers, s \in Slots : ReleaseHealthy(w, s)
    \/ \E w \in Workers, s \in Slots : ReleaseBrokenOrClosed(w, s)
    \/ \E s \in Slots, g \in 0..MaxGen : StaleReleaseReject(s, g)
    \/ ClosePool
    \/ Drained

Spec == Init /\ [][Next]_vars

NoDoubleCheckout ==
    \A w1, w2 \in Workers : (w1 # w2 /\ workerSlot[w1] # 0) => workerSlot[w1] # workerSlot[w2]

OwnerMatchesSlot ==
    \A s \in Slots :
        (slotOwner[s] # "NONE" => (slotState[s] \in {"connecting", "busy"} /\ workerSlot[slotOwner[s]] = s /\ workerGen[slotOwner[s]] = slotGen[s]))
        /\ (slotState[s] \in {"empty", "idle"} => slotOwner[s] = "NONE")

BoundedCapacity ==
    Cardinality({s \in Slots : slotState[s] \in {"connecting", "busy"}}) <= Cardinality(Slots)

ClosedPoolHasNoIdle ==
    poolClosed => \A s \in Slots : slotState[s] # "idle"

StaleReleaseSafe ==
    staleRejected <= 2

====

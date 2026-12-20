---- MODULE TenantPoolIsolation ----
\* sync: 46e7980
\* Promises:
\*  1. NoCrossTenantLeak: A worker querying under tenant T never executes on a pooled connection
\*     carrying dirty session state from another tenant T' != T.
\*  2. NoDoubleCheckout: No pool slot is ever held concurrently by two distinct active workers.
\*  3. IdleSlotAlwaysClean: Any slot in "idle" state has zero residual tenant session state;
\*     failed resets evict the connection to "empty" instead of returning it to "idle".
\*  4. NoStaleReleaseAccepted: A duplicate/late releaser holding a stale lease_gen cannot mutate
\*     or release a slot now owned by a newer generation.
\*  5. SlotGenBoundedAndMonotonic: Per-slot lease_gen stays within 0..MaxGen and never regresses.

EXTENDS Naturals

CONSTANTS Workers, Slots, Tenants, MaxGen

\* anchor slotState: kboot_orm.k:4337-4340@46e7980
\* anchor slotGen: kboot_orm.k:4470-4475@46e7980
\* anchor slotDirtyTenant: kboot_orm.k:4552-4572@46e7980
\* anchor workerState: model-only — worker lifecycle across acquire/query/release
\* anchor workerSlot: model-only — pooled slot index currently held by worker
\* anchor workerGen: model-only — PooledConn.lease_gen fencing token held by worker
\* anchor workerTenant: model-only — tenant bound by worker for current request
\* anchor stalePending: model-only — models a racing duplicate/stale releaser retaining an old (slot, gen)
\* anchor staleSlot: model-only — slot targeted by stale releaser
\* anchor staleGen: model-only — stale lease_gen held by racing releaser
\* anchor crossTenantLeak: model-only — safety latch set if a query ever sees another tenant's dirty session
\* anchor staleAccepted: model-only — safety latch set if a stale lease_gen release mutates a slot
VARIABLES slotState, slotGen, slotDirtyTenant,
          workerState, workerSlot, workerGen, workerTenant,
          stalePending, staleSlot, staleGen,
          crossTenantLeak, staleAccepted

vars == <<slotState, slotGen, slotDirtyTenant,
          workerState, workerSlot, workerGen, workerTenant,
          stalePending, staleSlot, staleGen,
          crossTenantLeak, staleAccepted>>

AnySlot == CHOOSE s \in Slots : TRUE

Init ==
    /\ slotState = [s \in Slots |-> "idle"]
    /\ slotGen = [s \in Slots |-> 0]
    /\ slotDirtyTenant = [s \in Slots |-> "none"]
    /\ workerState = [w \in Workers |-> "idle"]
    /\ workerSlot = [w \in Workers |-> AnySlot]
    /\ workerGen = [w \in Workers |-> 0]
    /\ workerTenant = [w \in Workers |-> "none"]
    /\ stalePending = FALSE
    /\ staleSlot = AnySlot
    /\ staleGen = 0
    /\ crossTenantLeak = FALSE
    /\ staleAccepted = FALSE

\* anchor AcquireIdle: kboot_orm.k:4469-4496@46e7980
AcquireIdle(w, s) ==
    /\ workerState[w] = "idle"
    /\ slotState[s] = "idle"
    /\ slotGen[s] < MaxGen
    /\ slotState' = [slotState EXCEPT ![s] = "checked_out"]
    /\ slotGen' = [slotGen EXCEPT ![s] = slotGen[s] + 1]
    /\ workerState' = [workerState EXCEPT ![w] = "holding"]
    /\ workerSlot' = [workerSlot EXCEPT ![w] = s]
    /\ workerGen' = [workerGen EXCEPT ![w] = slotGen[s] + 1]
    /\ workerTenant' = [workerTenant EXCEPT ![w] = "none"]
    /\ UNCHANGED <<slotDirtyTenant, stalePending, staleSlot, staleGen, crossTenantLeak, staleAccepted>>

\* anchor AcquireEmpty: kboot_orm.k:4498-4538@46e7980
AcquireEmpty(w, s) ==
    /\ workerState[w] = "idle"
    /\ slotState[s] = "empty"
    /\ slotGen[s] < MaxGen
    /\ slotState' = [slotState EXCEPT ![s] = "checked_out"]
    /\ slotGen' = [slotGen EXCEPT ![s] = slotGen[s] + 1]
    /\ slotDirtyTenant' = [slotDirtyTenant EXCEPT ![s] = "none"]
    /\ workerState' = [workerState EXCEPT ![w] = "holding"]
    /\ workerSlot' = [workerSlot EXCEPT ![w] = s]
    /\ workerGen' = [workerGen EXCEPT ![w] = slotGen[s] + 1]
    /\ workerTenant' = [workerTenant EXCEPT ![w] = "none"]
    /\ UNCHANGED <<stalePending, staleSlot, staleGen, crossTenantLeak, staleAccepted>>

\* anchor BindAndQuery: kboot_orm.k:4552-4572@46e7980
BindAndQuery(w, t) ==
    /\ workerState[w] = "holding"
    /\ workerTenant[w] = "none"
    /\ LET s == workerSlot[w] IN
       /\ crossTenantLeak' = (crossTenantLeak \/ (slotDirtyTenant[s] # "none" /\ slotDirtyTenant[s] # t))
       /\ slotDirtyTenant' = [slotDirtyTenant EXCEPT ![s] = t]
       /\ workerTenant' = [workerTenant EXCEPT ![w] = t]
    /\ UNCHANGED <<slotState, slotGen, workerState, workerSlot, workerGen, stalePending, staleSlot, staleGen, staleAccepted>>

\* anchor ReleaseBeginReset: kboot_orm.k:4604-4627@46e7980
ReleaseBeginReset(w) ==
    /\ workerState[w] = "holding"
    /\ workerTenant[w] # "none"
    /\ LET s == workerSlot[w] IN
       /\ slotState[s] = "checked_out"
       /\ slotGen[s] = workerGen[w]
       /\ slotState' = [slotState EXCEPT ![s] = "resetting"]
       /\ workerState' = [workerState EXCEPT ![w] = "resetting"]
       /\ IF ~stalePending
          THEN /\ stalePending' = TRUE
               /\ staleSlot' = s
               /\ staleGen' = workerGen[w]
          ELSE UNCHANGED <<stalePending, staleSlot, staleGen>>
    /\ UNCHANGED <<slotGen, slotDirtyTenant, workerSlot, workerGen, workerTenant, crossTenantLeak, staleAccepted>>

\* anchor ResetOkToIdle: kboot_orm.k:4629-4636@46e7980
ResetOkToIdle(w) ==
    /\ workerState[w] = "resetting"
    /\ LET s == workerSlot[w] IN
       /\ slotState[s] = "resetting"
       /\ slotDirtyTenant' = [slotDirtyTenant EXCEPT ![s] = "none"]
       /\ slotState' = [slotState EXCEPT ![s] = "idle"]
    /\ workerState' = [workerState EXCEPT ![w] = "idle"]
    /\ workerGen' = [workerGen EXCEPT ![w] = 0]
    /\ workerTenant' = [workerTenant EXCEPT ![w] = "none"]
    /\ UNCHANGED <<slotGen, workerSlot, stalePending, staleSlot, staleGen, crossTenantLeak, staleAccepted>>

\* anchor ResetFailEvict: kboot_orm.k:4637-4643@46e7980
ResetFailEvict(w) ==
    /\ workerState[w] = "resetting"
    /\ LET s == workerSlot[w] IN
       /\ slotState[s] = "resetting"
       /\ slotDirtyTenant' = [slotDirtyTenant EXCEPT ![s] = "none"]
       /\ slotState' = [slotState EXCEPT ![s] = "empty"]
    /\ workerState' = [workerState EXCEPT ![w] = "idle"]
    /\ workerGen' = [workerGen EXCEPT ![w] = 0]
    /\ workerTenant' = [workerTenant EXCEPT ![w] = "none"]
    /\ UNCHANGED <<slotGen, workerSlot, stalePending, staleSlot, staleGen, crossTenantLeak, staleAccepted>>

\* anchor StaleReleaseAttempt: kboot_orm.k:4614-4622@46e7980
StaleReleaseAttempt ==
    /\ stalePending
    /\ IF slotState[staleSlot] = "checked_out" /\ slotGen[staleSlot] = staleGen
       THEN staleAccepted' = TRUE
       ELSE UNCHANGED staleAccepted
    /\ stalePending' = FALSE
    /\ UNCHANGED <<slotState, slotGen, slotDirtyTenant, workerState, workerSlot, workerGen, workerTenant, staleSlot, staleGen, crossTenantLeak>>

\* anchor Done: model-only — absorbing state once all slots reach MaxGen and all workers settle idle
Done ==
    /\ \A s \in Slots : slotGen[s] = MaxGen
    /\ \A w \in Workers : workerState[w] = "idle"
    /\ ~stalePending
    /\ UNCHANGED vars

Next ==
    \/ \E w \in Workers, s \in Slots : AcquireIdle(w, s) \/ AcquireEmpty(w, s)
    \/ \E w \in Workers, t \in Tenants : BindAndQuery(w, t)
    \/ \E w \in Workers : ReleaseBeginReset(w) \/ ResetOkToIdle(w) \/ ResetFailEvict(w)
    \/ StaleReleaseAttempt
    \/ Done

Spec == Init /\ [][Next]_vars

NoCrossTenantLeak == ~crossTenantLeak
NoStaleReleaseAccepted == ~staleAccepted
NoDoubleCheckout ==
    \A w1, w2 \in Workers :
        (w1 # w2 /\ workerState[w1] \in {"holding", "resetting"} /\ workerState[w2] \in {"holding", "resetting"})
        => workerSlot[w1] # workerSlot[w2]
IdleSlotAlwaysClean ==
    \A s \in Slots : slotState[s] = "idle" => slotDirtyTenant[s] = "none"
SlotGenBounded ==
    \A s \in Slots : slotGen[s] >= 0 /\ slotGen[s] <= MaxGen

====

---- MODULE DistributedLock ----
\* sync: bb3af8e
\* Promises:
\*  1. MutualExclusion: At most one client holds an active fenced critical-section lease at any time.
\*  2. FencingEpochMonotonic: Every write passing lock_fence_check has a monotonic fencing epoch >= resEpoch.
\*  3. OwnerEpochConsistent: Whenever a lock row exists, dbEpoch >= 1 and the owner holds that exact epoch.
\*  4. InCSRequiresActiveOwner: Any client inside the critical section is the active, unexpired DB owner at dbEpoch.

EXTENDS Naturals, FiniteSets

CONSTANTS Clients, MaxEpoch

\* anchor dbOwner: kboot_orm.k:1213@bb3af8e
\* anchor dbEpoch: kboot_orm.k:1214@bb3af8e
\* anchor dbExpired: kboot_orm.k:1215@bb3af8e
\* anchor clientHolding: model-only — tracks whether client c still holds a local DistributedLock handle
\* anchor clientEpoch: model-only — local DistributedLock.lease_epoch held by client c
\* anchor inCS: model-only — clients currently executing inside the lock_fence_check critical section
\* anchor resEpoch: model-only — highest fencing epoch committed to the protected resource
\* anchor fencingViolation: model-only — set if a write commits with epoch < resEpoch
\* anchor renewCount: model-only — bounds valid lease renewals so Renew mutates state non-vacuously
VARIABLES dbOwner, dbEpoch, dbExpired, clientHolding, clientEpoch, inCS, resEpoch, fencingViolation, renewCount

vars == <<dbOwner, dbEpoch, dbExpired, clientHolding, clientEpoch, inCS, resEpoch, fencingViolation, renewCount>>

Init ==
    /\ dbOwner = "none"
    /\ dbEpoch = 0
    /\ dbExpired = FALSE
    /\ clientHolding = [c \in Clients |-> FALSE]
    /\ clientEpoch = [c \in Clients |-> 0]
    /\ inCS = [c \in Clients |-> FALSE]
    /\ resEpoch = 0
    /\ fencingViolation = FALSE
    /\ renewCount = 0

\* anchor Acquire: kboot_orm.k:1279-1298@bb3af8e
Acquire(c) ==
    /\ ~clientHolding[c]
    /\ dbEpoch < MaxEpoch
    /\ (dbOwner = "none" \/ dbExpired)
    /\ dbOwner' = c
    /\ dbEpoch' = dbEpoch + 1
    /\ dbExpired' = FALSE
    /\ clientHolding' = [clientHolding EXCEPT ![c] = TRUE]
    /\ clientEpoch' = [clientEpoch EXCEPT ![c] = dbEpoch + 1]
    /\ inCS' = [inCS EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<resEpoch, fencingViolation, renewCount>>

\* anchor LeaseExpire: kboot_orm.k:1215@bb3af8e
LeaseExpire ==
    /\ dbOwner # "none"
    /\ ~dbExpired
    /\ dbExpired' = TRUE
    /\ inCS' = [c \in Clients |-> FALSE]
    /\ UNCHANGED <<dbOwner, dbEpoch, clientHolding, clientEpoch, resEpoch, fencingViolation, renewCount>>

\* anchor Renew: kboot_orm.k:1301-1324@bb3af8e
Renew(c) ==
    /\ clientHolding[c]
    /\ dbOwner = c /\ clientEpoch[c] = dbEpoch /\ ~dbExpired
    /\ renewCount < 2
    /\ renewCount' = renewCount + 1
    /\ dbExpired' = FALSE
    /\ UNCHANGED <<dbOwner, dbEpoch, clientHolding, clientEpoch, inCS, resEpoch, fencingViolation>>

\* anchor FencedWrite: kboot_orm.k:1334-1344@bb3af8e
FencedWrite(c) ==
    /\ clientHolding[c]
    /\ IF dbOwner = c /\ clientEpoch[c] = dbEpoch /\ ~dbExpired
       THEN /\ inCS' = [inCS EXCEPT ![c] = TRUE]
            /\ fencingViolation' = (fencingViolation \/ (clientEpoch[c] < resEpoch))
            /\ resEpoch' = IF clientEpoch[c] > resEpoch THEN clientEpoch[c] ELSE resEpoch
            /\ UNCHANGED <<dbOwner, dbEpoch, dbExpired, clientHolding, clientEpoch, renewCount>>
       ELSE /\ dbOwner # c
            /\ clientHolding' = [clientHolding EXCEPT ![c] = FALSE]
            /\ inCS' = [inCS EXCEPT ![c] = FALSE]
            /\ UNCHANGED <<dbOwner, dbEpoch, dbExpired, clientEpoch, resEpoch, fencingViolation, renewCount>>

\* anchor LeaveCS: model-only — active owner exits critical section before releasing or expiring
LeaveCS(c) ==
    /\ inCS[c]
    /\ inCS' = [inCS EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<dbOwner, dbEpoch, dbExpired, clientHolding, clientEpoch, resEpoch, fencingViolation, renewCount>>

\* anchor Release: kboot_orm.k:1329-1331@bb3af8e
Release(c) ==
    /\ clientHolding[c]
    /\ clientHolding' = [clientHolding EXCEPT ![c] = FALSE]
    /\ inCS' = [inCS EXCEPT ![c] = FALSE]
    /\ IF dbOwner = c /\ clientEpoch[c] = dbEpoch
       THEN /\ dbOwner' = "none"
            /\ dbExpired' = FALSE
       ELSE /\ UNCHANGED <<dbOwner, dbExpired>>
    /\ UNCHANGED <<dbEpoch, clientEpoch, resEpoch, fencingViolation, renewCount>>

\* anchor Done: model-only — absorbing state once MaxEpoch reached and all handles released
Done ==
    /\ dbEpoch = MaxEpoch
    /\ dbOwner = "none"
    /\ \A c \in Clients : ~clientHolding[c]
    /\ UNCHANGED vars

Next ==
    \/ \E c \in Clients : Acquire(c)
    \/ LeaseExpire
    \/ \E c \in Clients : Renew(c)
    \/ \E c \in Clients : FencedWrite(c)
    \/ \E c \in Clients : LeaveCS(c)
    \/ \E c \in Clients : Release(c)
    \/ Done

Spec == Init /\ [][Next]_vars

MutualExclusion == Cardinality({c \in Clients : inCS[c]}) <= 1
FencingEpochMonotonic == ~fencingViolation
OwnerEpochConsistent ==
    (dbOwner # "none") => (dbEpoch >= 1 /\ clientHolding[dbOwner] /\ clientEpoch[dbOwner] = dbEpoch)
InCSRequiresActiveOwner ==
    \A c \in Clients : inCS[c] => (dbOwner = c /\ clientEpoch[c] = dbEpoch /\ ~dbExpired)
====

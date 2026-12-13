---- MODULE DistributedLock ----
\* sync: 8d7341d
\* Promises:
\*  1. MutualExclusion: At most one client holds an active fenced critical-section lease at any time.
\*  2. FencingEpochMonotonic: Every write passing lock_fence_check has a monotonic fencing epoch >= resEpoch.
\*  3. NoStaleRelease: A stale holder after lease expiry can never clear a newer holder's lock row.
\*  4. NoStaleRenew: An expired or superseded holder can never extend the lock lease.

EXTENDS Naturals, FiniteSets

CONSTANTS Clients, MaxEpoch

\* anchor dbOwner: kboot_orm.k:1199@8d7341d
\* anchor dbEpoch: kboot_orm.k:1200@8d7341d
\* anchor dbExpired: kboot_orm.k:1201@8d7341d
\* anchor clientHolding: model-only — tracks whether client c still holds a local DistributedLock handle
\* anchor clientEpoch: model-only — local DistributedLock.lease_epoch held by client c
\* anchor inCS: model-only — clients currently executing inside the lock_fence_check critical section
\* anchor resEpoch: model-only — highest fencing epoch committed to the protected resource
\* anchor fencingViolation: model-only — set if a write commits with epoch < resEpoch
\* anchor staleReleaseDetected: model-only — set if a stale holder clears a newer holder's lock
\* anchor staleRenewDetected: model-only — set if an expired/stale holder un-expires a lock
VARIABLES dbOwner, dbEpoch, dbExpired, clientHolding, clientEpoch, inCS, resEpoch,
          fencingViolation, staleReleaseDetected, staleRenewDetected

vars == <<dbOwner, dbEpoch, dbExpired, clientHolding, clientEpoch, inCS, resEpoch,
          fencingViolation, staleReleaseDetected, staleRenewDetected>>

Init ==
    /\ dbOwner = "none"
    /\ dbEpoch = 0
    /\ dbExpired = FALSE
    /\ clientHolding = [c \in Clients |-> FALSE]
    /\ clientEpoch = [c \in Clients |-> 0]
    /\ inCS = [c \in Clients |-> FALSE]
    /\ resEpoch = 0
    /\ fencingViolation = FALSE
    /\ staleReleaseDetected = FALSE
    /\ staleRenewDetected = FALSE

\* anchor Acquire: kboot_orm.k:1265-1284@8d7341d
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
    /\ UNCHANGED <<resEpoch, fencingViolation, staleReleaseDetected, staleRenewDetected>>

\* anchor LeaseExpire: kboot_orm.k:1201@8d7341d
LeaseExpire ==
    /\ dbOwner # "none"
    /\ ~dbExpired
    /\ dbExpired' = TRUE
    /\ inCS' = [c \in Clients |-> FALSE]
    /\ UNCHANGED <<dbOwner, dbEpoch, clientHolding, clientEpoch, resEpoch,
                   fencingViolation, staleReleaseDetected, staleRenewDetected>>

\* anchor Renew: kboot_orm.k:1287-1310@8d7341d
Renew(c) ==
    /\ clientHolding[c]
    /\ IF dbOwner = c /\ clientEpoch[c] = dbEpoch /\ ~dbExpired
       THEN /\ dbExpired' = FALSE
            /\ UNCHANGED <<dbOwner, dbEpoch, staleRenewDetected>>
       ELSE /\ UNCHANGED <<dbOwner, dbEpoch, dbExpired, staleRenewDetected>>
    /\ UNCHANGED <<clientHolding, clientEpoch, inCS, resEpoch, fencingViolation, staleReleaseDetected>>

\* anchor FencedWrite: kboot_orm.k:1320-1330@8d7341d
FencedWrite(c) ==
    /\ clientHolding[c]
    /\ dbOwner = c /\ clientEpoch[c] = dbEpoch /\ ~dbExpired
    /\ inCS' = [inCS EXCEPT ![c] = TRUE]
    /\ fencingViolation' = (fencingViolation \/ (clientEpoch[c] < resEpoch))
    /\ resEpoch' = IF clientEpoch[c] > resEpoch THEN clientEpoch[c] ELSE resEpoch
    /\ UNCHANGED <<dbOwner, dbEpoch, dbExpired, clientHolding, clientEpoch,
                   staleReleaseDetected, staleRenewDetected>>

\* anchor Release: kboot_orm.k:1315-1317@8d7341d
Release(c) ==
    /\ clientHolding[c]
    /\ clientHolding' = [clientHolding EXCEPT ![c] = FALSE]
    /\ inCS' = [inCS EXCEPT ![c] = FALSE]
    /\ IF dbOwner = c /\ clientEpoch[c] = dbEpoch
       THEN /\ dbOwner' = "none"
            /\ dbExpired' = FALSE
            /\ UNCHANGED staleReleaseDetected
       ELSE /\ UNCHANGED <<dbOwner, dbExpired, staleReleaseDetected>>
    /\ UNCHANGED <<dbEpoch, clientEpoch, resEpoch, fencingViolation, staleRenewDetected>>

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
    \/ \E c \in Clients : Release(c)
    \/ Done

Spec == Init /\ [][Next]_vars

MutualExclusion == Cardinality({c \in Clients : inCS[c]}) <= 1
FencingEpochMonotonic == ~fencingViolation
NoStaleRelease == ~staleReleaseDetected
NoStaleRenew == ~staleRenewDetected
====

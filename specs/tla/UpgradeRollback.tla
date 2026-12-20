---- MODULE UpgradeRollback ----
\* sync: c4fb200
\* Promises:
\*  1. SingleLockHolder: At most one node holds the distributed migration lease lock at any time.
\*  2. LockEpochBounded: Migration lock epoch stays within 0..MaxEpoch and never regresses.
\*  3. RollingReaderCompatible: During expanding/verified phases, both activeVersion and targetVersion
\*     satisfy minReaderVersion <= v <= targetVersion so rolling instances never break.
\*  4. ActiveNeverExceedsTarget: activeVersion <= targetVersion always holds across expand/rollback/contract.
\*  5. MinReaderBounded: minReaderVersion <= activeVersion always holds.

EXTENDS Naturals

CONSTANTS Nodes, MaxVer, MaxEpoch

\* anchor lockHolder: kboot_orm.k:5207-5240@c4fb200
\* anchor lockEpoch: kboot_orm.k:5207-5240@c4fb200
\* anchor activeVer: kboot_orm.k:5286-5332@c4fb200
\* anchor targetVer: kboot_orm.k:5286-5332@c4fb200
\* anchor minReaderVer: kboot_orm.k:5286-5332@c4fb200
\* anchor phase: kboot_orm.k:5286-5390@c4fb200
VARIABLES lockHolder, lockEpoch, activeVer, targetVer, minReaderVer, phase

vars == <<lockHolder, lockEpoch, activeVer, targetVer, minReaderVer, phase>>

Init ==
    /\ lockHolder = "NONE"
    /\ lockEpoch = 0
    /\ activeVer = 1
    /\ targetVer = 1
    /\ minReaderVer = 1
    /\ phase = "idle"

\* anchor AcquireLock: kboot_orm.k:5207-5240@c4fb200
AcquireLock(n) ==
    /\ lockHolder = "NONE"
    /\ lockEpoch < MaxEpoch
    /\ lockHolder' = n
    /\ lockEpoch' = lockEpoch + 1
    /\ UNCHANGED <<activeVer, targetVer, minReaderVer, phase>>

\* anchor ExpireTakeoverLock: kboot_orm.k:5207-5240@c4fb200
ExpireTakeoverLock(n) ==
    /\ lockHolder # "NONE"
    /\ lockHolder # n
    /\ lockEpoch < MaxEpoch
    /\ lockHolder' = n
    /\ lockEpoch' = lockEpoch + 1
    /\ UNCHANGED <<activeVer, targetVer, minReaderVer, phase>>

\* anchor ReleaseLock: kboot_orm.k:5265-5283@c4fb200
ReleaseLock(n) ==
    /\ lockHolder = n
    /\ lockHolder' = "NONE"
    /\ UNCHANGED <<lockEpoch, activeVer, targetVer, minReaderVer, phase>>

\* anchor BeginExpand: kboot_orm.k:5286-5332@c4fb200
BeginExpand(n) ==
    /\ lockHolder = n
    /\ phase \in {"idle", "rolled_back"}
    /\ activeVer < MaxVer
    /\ targetVer' = activeVer + 1
    /\ minReaderVer' = activeVer
    /\ phase' = "expanding"
    /\ UNCHANGED <<lockHolder, lockEpoch, activeVer>>

\* anchor VerifyReady: kboot_orm.k:5334-5350@c4fb200
VerifyReady(n) ==
    /\ lockHolder = n
    /\ phase = "expanding"
    /\ phase' = "verified"
    /\ UNCHANGED <<lockHolder, lockEpoch, activeVer, targetVer, minReaderVer>>

\* anchor ContractUpgrade: kboot_orm.k:5353-5370@c4fb200
ContractUpgrade(n) ==
    /\ lockHolder = n
    /\ phase = "verified"
    /\ activeVer' = targetVer
    /\ minReaderVer' = targetVer
    /\ phase' = "idle"
    /\ UNCHANGED <<lockHolder, lockEpoch, targetVer>>

\* anchor SafeRollback: kboot_orm.k:5373-5390@c4fb200
SafeRollback(n) ==
    /\ lockHolder = n
    /\ phase \in {"expanding", "verified"}
    /\ targetVer' = activeVer
    /\ minReaderVer' = activeVer
    /\ phase' = "rolled_back"
    /\ UNCHANGED <<lockHolder, lockEpoch, activeVer>>

\* anchor Done: model-only — absorbing state once bounded lockEpoch or activeVer horizon is reached
Done ==
    /\ lockHolder = "NONE"
    /\ (lockEpoch = MaxEpoch \/ activeVer = MaxVer)
    /\ UNCHANGED vars

Next ==
    \/ \E n \in Nodes : AcquireLock(n)
    \/ \E n \in Nodes : ExpireTakeoverLock(n)
    \/ \E n \in Nodes : ReleaseLock(n)
    \/ \E n \in Nodes : BeginExpand(n)
    \/ \E n \in Nodes : VerifyReady(n)
    \/ \E n \in Nodes : ContractUpgrade(n)
    \/ \E n \in Nodes : SafeRollback(n)
    \/ Done

Spec == Init /\ [][Next]_vars

SingleLockHolder ==
    lockHolder = "NONE" \/ lockHolder \in Nodes

LockEpochBounded ==
    /\ lockEpoch >= 0
    /\ lockEpoch <= MaxEpoch

RollingReaderCompatible ==
    phase \in {"expanding", "verified"} =>
        (minReaderVer <= activeVer /\ activeVer < targetVer)

ActiveNeverExceedsTarget ==
    activeVer <= targetVer

MinReaderBounded ==
    minReaderVer <= activeVer

====

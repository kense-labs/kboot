---- MODULE PgAsyncTxGuard ----
\* sync: bb5fdf5
\* Promises:
\*  1. NoDoubleFinalize: A transaction is committed or rolled back at most once (committedCount + rollbackCount <= 1 per tx).
\*  2. NoCommitAfterRollback: Once rolled back or cancelled/disposed, commit can never succeed.
\*  3. CleanConnectionOnRelease: A PgAsyncLease returned to the idle pool NEVER has an open transaction or dirty socket.
\*  4. EvictOnDirtyRollback: If ROLLBACK fails (broken socket), dirtySocket is set and pool release evicts the socket.

EXTENDS Naturals

CONSTANTS MaxCycles

\* anchor phase: kboot_orm.k:7059-7066@bb5fdf5
\* anchor txActive: kboot_orm.k:7061-7063@bb5fdf5
\* anchor dirtySocket: kboot_orm.k:7064@bb5fdf5
\* anchor leaseState: kboot_orm.k:7138-7142@bb5fdf5
\* anchor commits: model-only — counts committed outcomes in the current transaction cycle
\* anchor rollbacks: model-only — counts rollback outcomes in the current transaction cycle
\* anchor cycle: model-only — bounds sequential checkout/transaction cycles
VARIABLES phase, txActive, dirtySocket, leaseState, commits, rollbacks, cycle

vars == <<phase, txActive, dirtySocket, leaseState, commits, rollbacks, cycle>>

Init ==
    /\ phase = "idle"
    /\ txActive = FALSE
    /\ dirtySocket = FALSE
    /\ leaseState = "idle"
    /\ commits = 0
    /\ rollbacks = 0
    /\ cycle = 0

\* anchor AcquireLease: model-only — checks out a clean idle socket from PgAsyncPool
AcquireLease ==
    /\ phase = "idle"
    /\ leaseState = "idle"
    /\ cycle < MaxCycles
    /\ leaseState' = "busy"
    /\ phase' = "checked_out"
    /\ dirtySocket' = FALSE
    /\ commits' = 0
    /\ rollbacks' = 0
    /\ UNCHANGED <<txActive, cycle>>

\* anchor BeginTx: kboot_orm.k:7076-7090@bb5fdf5
BeginTx ==
    /\ phase = "checked_out"
    /\ leaseState = "busy"
    /\ ~txActive
    /\ txActive' = TRUE
    /\ phase' = "in_tx"
    /\ UNCHANGED <<dirtySocket, leaseState, commits, rollbacks, cycle>>

\* anchor CommitOk: kboot_orm.k:7092-7102@bb5fdf5
CommitOk ==
    /\ phase = "in_tx"
    /\ txActive
    /\ commits = 0
    /\ rollbacks = 0
    /\ txActive' = FALSE
    /\ commits' = commits + 1
    /\ phase' = "committed"
    /\ UNCHANGED <<dirtySocket, leaseState, rollbacks, cycle>>

\* anchor CommitFailRollbackOk: kboot_orm.k:7103-7109@bb5fdf5
CommitFailRollbackOk ==
    /\ phase = "in_tx"
    /\ txActive
    /\ commits = 0
    /\ rollbacks = 0
    /\ txActive' = FALSE
    /\ rollbacks' = rollbacks + 1
    /\ phase' = "rolled_back"
    /\ UNCHANGED <<dirtySocket, leaseState, commits, cycle>>

\* anchor CommitFailRollbackDirty: kboot_orm.k:7103-7109@bb5fdf5
CommitFailRollbackDirty ==
    /\ phase = "in_tx"
    /\ txActive
    /\ commits = 0
    /\ rollbacks = 0
    /\ txActive' = FALSE
    /\ rollbacks' = rollbacks + 1
    /\ dirtySocket' = TRUE
    /\ phase' = "rolled_back"
    /\ UNCHANGED <<leaseState, commits, cycle>>

\* anchor ExplicitRollbackOrDisposeOk: kboot_orm.k:7111-7135@bb5fdf5
ExplicitRollbackOrDisposeOk ==
    /\ phase = "in_tx"
    /\ txActive
    /\ commits = 0
    /\ rollbacks = 0
    /\ txActive' = FALSE
    /\ rollbacks' = rollbacks + 1
    /\ phase' = "rolled_back"
    /\ UNCHANGED <<dirtySocket, leaseState, commits, cycle>>

\* anchor DisposeRollbackDirty: kboot_orm.k:7126-7135@bb5fdf5
DisposeRollbackDirty ==
    /\ phase = "in_tx"
    /\ txActive
    /\ commits = 0
    /\ rollbacks = 0
    /\ txActive' = FALSE
    /\ rollbacks' = rollbacks + 1
    /\ dirtySocket' = TRUE
    /\ phase' = "rolled_back"
    /\ UNCHANGED <<leaseState, commits, cycle>>

\* anchor ReleaseCleanToPool: kboot_orm.k:7138-7142@bb5fdf5
ReleaseCleanToPool ==
    /\ phase \in {"committed", "rolled_back"}
    /\ ~txActive
    /\ ~dirtySocket
    /\ leaseState = "busy"
    /\ leaseState' = "idle"
    /\ phase' = "idle"
    /\ cycle' = cycle + 1
    /\ UNCHANGED <<txActive, dirtySocket, commits, rollbacks>>

\* anchor ReleaseEvictDirty: kboot_orm.k:7138-7142@bb5fdf5
ReleaseEvictDirty ==
    /\ phase = "rolled_back"
    /\ ~txActive
    /\ dirtySocket
    /\ leaseState = "busy"
    /\ leaseState' = "evicted"
    /\ phase' = "evicted"
    /\ cycle' = cycle + 1
    /\ UNCHANGED <<txActive, dirtySocket, commits, rollbacks>>

\* anchor ReconnectAfterEvict: model-only — opens fresh clean socket for next cycle after eviction
ReconnectAfterEvict ==
    /\ phase = "evicted"
    /\ leaseState = "evicted"
    /\ cycle < MaxCycles
    /\ leaseState' = "idle"
    /\ phase' = "idle"
    /\ dirtySocket' = FALSE
    /\ UNCHANGED <<txActive, commits, rollbacks, cycle>>

\* anchor Done: model-only — terminal stuttering step after MaxCycles completed
Done ==
    /\ phase \in {"idle", "evicted"}
    /\ cycle = MaxCycles
    /\ UNCHANGED vars

Next ==
    \/ AcquireLease
    \/ BeginTx
    \/ CommitOk
    \/ CommitFailRollbackOk
    \/ CommitFailRollbackDirty
    \/ ExplicitRollbackOrDisposeOk
    \/ DisposeRollbackDirty
    \/ ReleaseCleanToPool
    \/ ReleaseEvictDirty
    \/ ReconnectAfterEvict
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"idle", "checked_out", "in_tx", "committed", "rolled_back", "evicted"}
    /\ txActive \in BOOLEAN
    /\ dirtySocket \in BOOLEAN
    /\ leaseState \in {"idle", "busy", "evicted"}
    /\ commits \in 0..1
    /\ rollbacks \in 0..1
    /\ cycle \in 0..MaxCycles

NoDoubleFinalize ==
    commits + rollbacks <= 1

NoCommitAfterRollback ==
    ~(commits > 0 /\ rollbacks > 0)

CleanConnectionOnRelease ==
    (leaseState = "idle") => (~txActive /\ ~dirtySocket)

EvictOnDirtyRollback ==
    (dirtySocket /\ leaseState /= "busy") => (leaseState = "evicted")

====

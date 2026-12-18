---- MODULE OptimisticLock ----
\* sync: 6cffc39
\* Promises:
\*  1. NoLostUpdate: Persisted aggregate version strictly equals 1 + committedWrites
\*     under concurrent read-modify-write across multiple actors (no silent overwrites).
\*  2. VersionMonotonic: Persisted version is always >= 1 and never falls behind committed writes.

EXTENDS Naturals

CONSTANTS Actors

\* anchor dbVersion: packages/kboot-orm/kboot_orm.k:130@6cffc39
\* anchor committedWrites: packages/kboot-orm/kboot_orm.k:141@6cffc39
\* anchor loadedVer: packages/kboot-ddd/kboot_ddd.k:416@6cffc39
\* anchor nextVer: packages/kboot-ddd/kboot_ddd.k:446@6cffc39
\* anchor pc: model-only — actor progress through reconstitute -> touch -> db_cas_version -> commit/rollback
\* anchor retried: model-only — bounds each actor to at most one retry after 409 conflict
\* anchor txActive: model-only — single-writer SQLite tx lock while an actor has an uncommitted CAS write
\* anchor txRolledBack: model-only — bounds at most one tx rollback per actor (verifies Pass-3 loadedVer preservation)
VARIABLES dbVersion, committedWrites, loadedVer, nextVer, pc, retried, txActive, txRolledBack

vars == <<dbVersion, committedWrites, loadedVer, nextVer, pc, retried, txActive, txRolledBack>>

Init ==
    /\ dbVersion = 1
    /\ committedWrites = 0
    /\ loadedVer = [a \in Actors |-> 0]
    /\ nextVer = [a \in Actors |-> 0]
    /\ pc = [a \in Actors |-> "init"]
    /\ retried = [a \in Actors |-> FALSE]
    /\ txActive = FALSE
    /\ txRolledBack = [a \in Actors |-> FALSE]

\* anchor LoadAndTouch: packages/kboot-ddd/kboot_ddd.k:435-449@6cffc39
LoadAndTouch(a) ==
    /\ pc[a] = "init"
    /\ loadedVer' = [loadedVer EXCEPT ![a] = dbVersion]
    /\ nextVer' = [nextVer EXCEPT ![a] = dbVersion + 1]
    /\ pc' = [pc EXCEPT ![a] = "loaded"]
    /\ UNCHANGED <<dbVersion, committedWrites, retried, txActive, txRolledBack>>

\* anchor CasPersist: packages/kboot-orm/kboot_orm.k:124-146@6cffc39
CasPersist(a) ==
    /\ pc[a] = "loaded"
    /\ ~txActive
    /\ IF dbVersion = loadedVer[a]
       THEN /\ txActive' = TRUE
            /\ pc' = [pc EXCEPT ![a] = "in_tx_written"]
            /\ UNCHANGED <<dbVersion, committedWrites>>
       ELSE /\ UNCHANGED <<dbVersion, committedWrites, txActive>>
            /\ pc' = [pc EXCEPT ![a] = "conflict"]
    /\ UNCHANGED <<loadedVer, nextVer, retried, txRolledBack>>

\* anchor CommitTx: model-only — commits buffered CAS write and advances dbVersion
CommitTx(a) ==
    /\ pc[a] = "in_tx_written"
    /\ txActive
    /\ dbVersion' = nextVer[a]
    /\ committedWrites' = committedWrites + 1
    /\ txActive' = FALSE
    /\ pc' = [pc EXCEPT ![a] = "done"]
    /\ UNCHANGED <<loadedVer, nextVer, retried, txRolledBack>>

\* anchor RollbackTx: model-only — rolls back uncommitted CAS write while keeping loadedVer intact (Pass-3 fix)
RollbackTx(a) ==
    /\ pc[a] = "in_tx_written"
    /\ txActive
    /\ ~txRolledBack[a]
    /\ txActive' = FALSE
    /\ txRolledBack' = [txRolledBack EXCEPT ![a] = TRUE]
    /\ pc' = [pc EXCEPT ![a] = "loaded"]
    /\ UNCHANGED <<dbVersion, committedWrites, loadedVer, nextVer, retried>>

\* anchor RetryAfterConflict: model-only — caller reloads aggregate after receiving 409 Concurrency
RetryAfterConflict(a) ==
    /\ pc[a] = "conflict"
    /\ ~retried[a]
    /\ retried' = [retried EXCEPT ![a] = TRUE]
    /\ pc' = [pc EXCEPT ![a] = "init"]
    /\ UNCHANGED <<dbVersion, committedWrites, loadedVer, nextVer, txActive, txRolledBack>>

\* anchor GiveUpAfterConflict: model-only — caller surfaces 409 Concurrency to client
GiveUpAfterConflict(a) ==
    /\ pc[a] = "conflict"
    /\ pc' = [pc EXCEPT ![a] = "done"]
    /\ UNCHANGED <<dbVersion, committedWrites, loadedVer, nextVer, retried, txActive, txRolledBack>>

\* anchor Done: model-only — all actors completed or surfaced 409 conflict
Done ==
    /\ ~txActive
    /\ \A a \in Actors : pc[a] = "done"
    /\ UNCHANGED vars

Next ==
    \/ \E a \in Actors :
         \/ LoadAndTouch(a)
         \/ CasPersist(a)
         \/ CommitTx(a)
         \/ RollbackTx(a)
         \/ RetryAfterConflict(a)
         \/ GiveUpAfterConflict(a)
    \/ Done

Spec == Init /\ [][Next]_vars

NoLostUpdate == dbVersion = 1 + committedWrites
VersionMonotonic == dbVersion >= 1 /\ committedWrites <= dbVersion - 1
====

---- MODULE NestedTxSavepoint ----
\* sync: ea9d4b7
\* Promises:
\*  1. OuterRollbackDiscardsAll: Aborting the outer transaction discards both outer writes and any
\*     previously released inner savepoint writes; committedWrites remains empty.
\*  2. RollbackOnlyBlocksCommit: Once rollbackOnly is marked (in outer or nested scope), the outer
\*     transaction can never commit.
\*  3. DepthConsistentWithState: Transaction depth is 0 iff no transaction is active, and 1..2 while active.
\*  4. InnerWritesNeverCommittedDirectly: While inside a nested savepoint (depth = 2), writes are
\*     staged only inside the savepoint and never prematurely committed.

EXTENDS Naturals

CONSTANTS Writes

\* anchor txState: kboot_orm.k:5007-5024@ea9d4b7
\* anchor depth: kboot_orm.k:4991-4995@ea9d4b7
\* anchor rollbackOnly: kboot_orm.k:5001-5003@ea9d4b7
\* anchor outerWrites: model-only — uncommitted writes buffered in outer transaction
\* anchor innerWrites: model-only — uncommitted writes buffered in active nested savepoint
\* anchor committedWrites: model-only — durably committed writes visible after outer COMMIT
VARIABLES txState, depth, rollbackOnly, outerWrites, innerWrites, committedWrites

vars == <<txState, depth, rollbackOnly, outerWrites, innerWrites, committedWrites>>

Init ==
    /\ txState = "idle"
    /\ depth = 0
    /\ rollbackOnly = FALSE
    /\ outerWrites = {}
    /\ innerWrites = {}
    /\ committedWrites = {}

\* anchor BeginOuter: kboot_orm.k:5007-5013@ea9d4b7
BeginOuter ==
    /\ txState = "idle"
    /\ txState' = "active"
    /\ depth' = 1
    /\ rollbackOnly' = FALSE
    /\ UNCHANGED <<outerWrites, innerWrites, committedWrites>>

\* anchor OuterWrite: model-only — DML executed in outer transaction body
OuterWrite(w) ==
    /\ txState = "active"
    /\ depth = 1
    /\ outerWrites' = outerWrites \cup {w}
    /\ UNCHANGED <<txState, depth, rollbackOnly, innerWrites, committedWrites>>

\* anchor BeginSavepoint: kboot_orm.k:5026-5033@ea9d4b7
BeginSavepoint ==
    /\ txState = "active"
    /\ depth = 1
    /\ depth' = 2
    /\ innerWrites' = {}
    /\ UNCHANGED <<txState, rollbackOnly, outerWrites, committedWrites>>

\* anchor InnerWrite: model-only — DML executed inside nested savepoint body
InnerWrite(w) ==
    /\ txState = "active"
    /\ depth = 2
    /\ innerWrites' = innerWrites \cup {w}
    /\ UNCHANGED <<txState, depth, rollbackOnly, outerWrites, committedWrites>>

\* anchor MarkRollbackOnly: kboot_orm.k:5001-5003@ea9d4b7
MarkRollbackOnly ==
    /\ txState = "active"
    /\ depth \in {1, 2}
    /\ ~rollbackOnly
    /\ rollbackOnly' = TRUE
    /\ UNCHANGED <<txState, depth, outerWrites, innerWrites, committedWrites>>

\* anchor CommitSavepoint: kboot_orm.k:5049-5051@ea9d4b7
CommitSavepoint ==
    /\ txState = "active"
    /\ depth = 2
    /\ ~rollbackOnly
    /\ outerWrites' = outerWrites \cup innerWrites
    /\ innerWrites' = {}
    /\ depth' = 1
    /\ UNCHANGED <<txState, rollbackOnly, committedWrites>>

\* anchor RollbackSavepoint: kboot_orm.k:5038-5047@ea9d4b7
RollbackSavepoint ==
    /\ txState = "active"
    /\ depth = 2
    /\ innerWrites' = {}
    /\ depth' = 1
    /\ UNCHANGED <<txState, rollbackOnly, outerWrites, committedWrites>>

\* anchor CommitOuter: kboot_orm.k:5015-5023@ea9d4b7
CommitOuter ==
    /\ txState = "active"
    /\ depth = 1
    /\ ~rollbackOnly
    /\ committedWrites' = outerWrites
    /\ outerWrites' = {}
    /\ depth' = 0
    /\ txState' = "committed"
    /\ UNCHANGED <<rollbackOnly, innerWrites>>

\* anchor RollbackOuter: kboot_orm.k:5015-5022@ea9d4b7
RollbackOuter ==
    /\ txState = "active"
    /\ depth = 1
    /\ outerWrites' = {}
    /\ innerWrites' = {}
    /\ committedWrites' = {}
    /\ depth' = 0
    /\ txState' = "rolled_back"
    /\ UNCHANGED <<rollbackOnly>>

\* anchor Done: model-only — absorbing terminal state after outer commit or rollback
Done ==
    /\ txState \in {"committed", "rolled_back"}
    /\ UNCHANGED vars

Next ==
    \/ BeginOuter
    \/ \E w \in Writes : OuterWrite(w)
    \/ BeginSavepoint
    \/ \E w \in Writes : InnerWrite(w)
    \/ MarkRollbackOnly
    \/ CommitSavepoint
    \/ RollbackSavepoint
    \/ CommitOuter
    \/ RollbackOuter
    \/ Done

Spec == Init /\ [][Next]_vars

OuterRollbackDiscardsAll ==
    txState = "rolled_back" => committedWrites = {}

RollbackOnlyBlocksCommit ==
    rollbackOnly => txState # "committed"

DepthConsistentWithState ==
    /\ (txState = "active" => depth \in {1, 2})
    /\ (txState # "active" => depth = 0)

InnerWritesNeverCommittedDirectly ==
    depth = 2 => committedWrites = {}

====

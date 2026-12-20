---- MODULE MigrationLedger ----
\* sync: ea9d4b7
\* Promises:
\*  1. LedgerMatchesSchema: A migration version is recorded in `_kboot_migrations` iff its DDL
\*     changes are committed in the schema; failed SQL rollbacks leave zero partial state.
\*  2. AppliedHasChecksum: Every applied migration version has a recorded SHA-256 checksum.
\*  3. UnappliedHasNoChecksum: Every unapplied/rolled-back version has no stale checksum record.
\*  4. NoDoubleApply: An applied migration is never executed twice without an intervening rollback.

EXTENDS Naturals

CONSTANTS Versions, Checksums

\* anchor applied: kboot_orm.k:1982-2027@ea9d4b7
\* anchor recordedSha: kboot_orm.k:2028-2041@ea9d4b7
\* anchor schemaApplied: kboot_orm.k:2009-2013@ea9d4b7
\* anchor applyCount: model-only — counts active executions of each migration version
\* anchor driftRejected: model-only — tracks checksum drift rejections
\* anchor ddlFailed: model-only — tracks rolled-back DDL failures
VARIABLES applied, recordedSha, schemaApplied, applyCount, driftRejected, ddlFailed

vars == <<applied, recordedSha, schemaApplied, applyCount, driftRejected, ddlFailed>>

Init ==
    /\ applied = {}
    /\ recordedSha = [v \in Versions |-> "NONE"]
    /\ schemaApplied = [v \in Versions |-> FALSE]
    /\ applyCount = [v \in Versions |-> 0]
    /\ driftRejected = FALSE
    /\ ddlFailed = FALSE

\* anchor ApplyFresh: kboot_orm.k:2009-2046@ea9d4b7
ApplyFresh(v, h) ==
    /\ v \notin applied
    /\ applied' = applied \cup {v}
    /\ recordedSha' = [recordedSha EXCEPT ![v] = h]
    /\ schemaApplied' = [schemaApplied EXCEPT ![v] = TRUE]
    /\ applyCount' = [applyCount EXCEPT ![v] = applyCount[v] + 1]
    /\ UNCHANGED <<driftRejected, ddlFailed>>

\* anchor ApplyFailRollback: kboot_orm.k:2009-2013@ea9d4b7
ApplyFailRollback(v) ==
    /\ v \notin applied
    /\ ddlFailed' = TRUE
    /\ UNCHANGED <<applied, recordedSha, schemaApplied, applyCount, driftRejected>>

\* anchor VerifyIdempotentSkip: kboot_orm.k:1982-2007@ea9d4b7
VerifyIdempotentSkip(v) ==
    /\ v \in applied
    /\ UNCHANGED vars

\* anchor RejectChecksumDrift: kboot_orm.k:2003-2006@ea9d4b7
RejectChecksumDrift(v, h) ==
    /\ v \in applied
    /\ h # recordedSha[v]
    /\ driftRejected' = TRUE
    /\ UNCHANGED <<applied, recordedSha, schemaApplied, applyCount, ddlFailed>>

\* anchor RollbackMigration: kboot_orm.k:2050-2087@ea9d4b7
RollbackMigration(v) ==
    /\ v \in applied
    /\ applied' = applied \ {v}
    /\ recordedSha' = [recordedSha EXCEPT ![v] = "NONE"]
    /\ schemaApplied' = [schemaApplied EXCEPT ![v] = FALSE]
    /\ applyCount' = [applyCount EXCEPT ![v] = 0]
    /\ UNCHANGED <<driftRejected, ddlFailed>>

Next ==
    \/ \E v \in Versions, h \in Checksums : ApplyFresh(v, h)
    \/ \E v \in Versions : ApplyFailRollback(v)
    \/ \E v \in Versions : VerifyIdempotentSkip(v)
    \/ \E v \in Versions, h \in Checksums : RejectChecksumDrift(v, h)
    \/ \E v \in Versions : RollbackMigration(v)

Spec == Init /\ [][Next]_vars

LedgerMatchesSchema ==
    \A v \in Versions : (v \in applied) <=> schemaApplied[v]

AppliedHasChecksum ==
    \A v \in Versions : (v \in applied) => recordedSha[v] # "NONE"

UnappliedHasNoChecksum ==
    \A v \in Versions : (v \notin applied) => recordedSha[v] = "NONE"

NoDoubleApply ==
    \A v \in Versions : applyCount[v] <= 1

====

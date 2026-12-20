---- MODULE StreamConsumerOffset ----
\* sync: e83881c
\* Promises:
\*  1. EffectAtMostOnce: Every stream offset applies its business side effect at most once
\*     even under concurrent consumers, duplicate delivery, and rollback retries.
\*  2. SeenMatchesEffect: An event is recorded in _kboot_stream_seen iff its business effect committed once.
\*  3. OffsetNeverExceedsApplied: committedOffset never points to an offset whose effect has not committed.
\*  4. NoEffectAfterConflictHalt: Once a conflicting payload_hash halts the consumer group,
\*     no subsequent message applies any effect or advances committedOffset.

EXTENDS Naturals

CONSTANTS Consumers, Offsets

\* anchor committedOffset: kboot_mesh.k:831@e83881c
\* anchor halted: kboot_mesh.k:832@e83881c
\* anchor seenHash: kboot_mesh.k:838-843@e83881c
\* anchor effectCount: model-only — total committed business side effects applied per offset
\* anchor rollbackTried: model-only — bounds handler rollback retries for finite state exploration
\* anchor dupTried: model-only — bounds duplicate redelivery attempts per offset
\* anchor haltRejectTried: model-only — tracks halted-state rejection check coverage
\* anchor effectAfterHalt: model-only — safety latch set if any effect ever commits after halted=TRUE
VARIABLES committedOffset, halted, seenHash, effectCount,
          rollbackTried, dupTried, haltRejectTried, effectAfterHalt

vars == <<committedOffset, halted, seenHash, effectCount,
          rollbackTried, dupTried, haltRejectTried, effectAfterHalt>>

Init ==
    /\ committedOffset = 0
    /\ halted = FALSE
    /\ seenHash = [off \in Offsets |-> "none"]
    /\ effectCount = [off \in Offsets |-> 0]
    /\ rollbackTried = FALSE
    /\ dupTried = [off \in Offsets |-> FALSE]
    /\ haltRejectTried = FALSE
    /\ effectAfterHalt = FALSE

\* anchor ConsumeFreshCommit: kboot_mesh.k:875-975@e83881c
ConsumeFreshCommit(c, off) ==
    /\ ~halted
    /\ seenHash[off] = "none"
    /\ seenHash' = [seenHash EXCEPT ![off] = "p1"]
    /\ effectCount' = [effectCount EXCEPT ![off] = effectCount[off] + 1]
    /\ committedOffset' = IF off > committedOffset THEN off ELSE committedOffset
    /\ effectAfterHalt' = (effectAfterHalt \/ halted)
    /\ UNCHANGED <<halted, rollbackTried, dupTried, haltRejectTried>>

\* anchor ConsumeDuplicateSameHash: kboot_mesh.k:905-913@e83881c
ConsumeDuplicateSameHash(c, off) ==
    /\ ~halted
    /\ seenHash[off] = "p1"
    /\ ~dupTried[off]
    /\ dupTried' = [dupTried EXCEPT ![off] = TRUE]
    /\ UNCHANGED <<committedOffset, halted, seenHash, effectCount, rollbackTried, haltRejectTried, effectAfterHalt>>

\* anchor ConsumeConflictDiffHash: kboot_mesh.k:914-931@e83881c
ConsumeConflictDiffHash(c, off) ==
    /\ ~halted
    /\ seenHash[off] = "p1"
    /\ halted' = TRUE
    /\ UNCHANGED <<committedOffset, seenHash, effectCount, rollbackTried, dupTried, haltRejectTried, effectAfterHalt>>

\* anchor ConsumeHandlerRollback: kboot_mesh.k:936-940@e83881c
ConsumeHandlerRollback(c, off) ==
    /\ ~halted
    /\ seenHash[off] = "none"
    /\ ~rollbackTried
    /\ rollbackTried' = TRUE
    /\ UNCHANGED <<committedOffset, halted, seenHash, effectCount, dupTried, haltRejectTried, effectAfterHalt>>

\* anchor ConsumeWhileHaltedRejected: kboot_mesh.k:890-894@e83881c
ConsumeWhileHaltedRejected(c, off) ==
    /\ halted
    /\ ~haltRejectTried
    /\ haltRejectTried' = TRUE
    /\ UNCHANGED <<committedOffset, halted, seenHash, effectCount, rollbackTried, dupTried, effectAfterHalt>>

\* anchor Done: model-only — absorbing state once halted (and rejection checked) or all offsets committed
Done ==
    /\ ( \/ (halted /\ haltRejectTried)
         \/ (\A off \in Offsets : seenHash[off] = "p1") )
    /\ UNCHANGED vars

Next ==
    \/ \E c \in Consumers, off \in Offsets :
        \/ ConsumeFreshCommit(c, off)
        \/ ConsumeDuplicateSameHash(c, off)
        \/ ConsumeConflictDiffHash(c, off)
        \/ ConsumeHandlerRollback(c, off)
        \/ ConsumeWhileHaltedRejected(c, off)
    \/ Done

Spec == Init /\ [][Next]_vars

EffectAtMostOnce == \A off \in Offsets : effectCount[off] <= 1
SeenMatchesEffect == \A off \in Offsets : (seenHash[off] # "none") <=> (effectCount[off] = 1)
OffsetNeverExceedsApplied == committedOffset = 0 \/ seenHash[committedOffset] # "none"
NoEffectAfterConflictHalt == ~effectAfterHalt

====

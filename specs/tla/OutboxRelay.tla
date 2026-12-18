---- MODULE OutboxRelay ----
\* sync: 6cffc39
\* Promises:
\*  1. NoPhantomOutbox: An outbox event is never visible unless the UoW transaction committed.
\*  2. PublishCommitAtMostOnce: Even under relay crash, lease reclaim, and stale relay ack,
\*     the outbox event transitions to published at most once.
\*  3. PublishedMatchesCount: outboxStatus = "published" iff publishedCommits = 1.
\*  4. AttemptsBounded: Outbox attempts never exceed MaxAttempts, and lease reclaim dead-letters capped rows.

EXTENDS Naturals

CONSTANTS Relays, MaxAttempts

\* anchor txOutcome: packages/kboot-ddd/kboot_ddd.k:680-694@6cffc39
\* anchor outboxStatus: packages/kboot-orm/kboot_orm.k:305@6cffc39
\* anchor outboxEpoch: packages/kboot-orm/kboot_orm.k:307@6cffc39
\* anchor outboxAttempts: packages/kboot-orm/kboot_orm.k:306@6cffc39
\* anchor publishedCommits: packages/kboot-orm/kboot_orm.k:495@6cffc39
\* anchor relayState: model-only — relay worker lifecycle after claim
\* anchor relayEpoch: model-only — ClaimedOutboxEvent.lease_epoch held by relay
\* anchor relayAttempts: model-only — ClaimedOutboxEvent.attempts held by relay
VARIABLES txOutcome, outboxStatus, outboxEpoch, outboxAttempts, publishedCommits,
          relayState, relayEpoch, relayAttempts

vars == <<txOutcome, outboxStatus, outboxEpoch, outboxAttempts, publishedCommits,
          relayState, relayEpoch, relayAttempts>>

Init ==
    /\ txOutcome = "init"
    /\ outboxStatus = "none"
    /\ outboxEpoch = 0
    /\ outboxAttempts = 0
    /\ publishedCommits = 0
    /\ relayState = [r \in Relays |-> "idle"]
    /\ relayEpoch = [r \in Relays |-> 0]
    /\ relayAttempts = [r \in Relays |-> 0]

\* anchor CommitWithOutbox: packages/kboot-orm/kboot_orm.k:358-386@6cffc39
CommitWithOutbox ==
    /\ txOutcome = "init"
    /\ txOutcome' = "committed"
    /\ outboxStatus' = "pending"
    /\ UNCHANGED <<outboxEpoch, outboxAttempts, publishedCommits, relayState, relayEpoch, relayAttempts>>

\* anchor RollbackTx: packages/kboot-ddd/kboot_ddd.k:689-694@6cffc39
RollbackTx ==
    /\ txOutcome = "init"
    /\ txOutcome' = "rolled_back"
    /\ UNCHANGED <<outboxStatus, outboxEpoch, outboxAttempts, publishedCommits, relayState, relayEpoch, relayAttempts>>

\* anchor ClaimOutbox: packages/kboot-orm/kboot_orm.k:422-492@6cffc39
ClaimOutbox(r) ==
    /\ relayState[r] = "idle"
    /\ outboxStatus = "pending"
    /\ outboxAttempts < MaxAttempts
    /\ outboxStatus' = "publishing"
    /\ outboxAttempts' = outboxAttempts + 1
    /\ outboxEpoch' = outboxEpoch + 1
    /\ relayState' = [relayState EXCEPT ![r] = "holding"]
    /\ relayEpoch' = [relayEpoch EXCEPT ![r] = outboxEpoch + 1]
    /\ relayAttempts' = [relayAttempts EXCEPT ![r] = outboxAttempts + 1]
    /\ UNCHANGED <<txOutcome, publishedCommits>>

\* anchor PublishOk: packages/kboot-orm/kboot_orm.k:495-510@6cffc39
PublishOk(r) ==
    /\ relayState[r] \in {"holding", "stale"}
    /\ IF outboxStatus = "publishing" /\ outboxEpoch = relayEpoch[r]
       THEN /\ outboxStatus' = "published"
            /\ publishedCommits' = publishedCommits + 1
       ELSE /\ UNCHANGED <<outboxStatus, publishedCommits>>
    /\ relayState' = [relayState EXCEPT ![r] = "idle"]
    /\ relayEpoch' = [relayEpoch EXCEPT ![r] = 0]
    /\ relayAttempts' = [relayAttempts EXCEPT ![r] = 0]
    /\ UNCHANGED <<txOutcome, outboxEpoch, outboxAttempts>>

\* anchor PublishFail: packages/kboot-orm/kboot_orm.k:513-534@6cffc39
PublishFail(r) ==
    /\ relayState[r] \in {"holding", "stale"}
    /\ IF outboxStatus = "publishing" /\ outboxEpoch = relayEpoch[r]
       THEN IF relayAttempts[r] >= MaxAttempts
            THEN outboxStatus' = "dead_letter"
            ELSE outboxStatus' = "pending"
       ELSE UNCHANGED outboxStatus
    /\ relayState' = [relayState EXCEPT ![r] = "idle"]
    /\ relayEpoch' = [relayEpoch EXCEPT ![r] = 0]
    /\ relayAttempts' = [relayAttempts EXCEPT ![r] = 0]
    /\ UNCHANGED <<txOutcome, outboxEpoch, outboxAttempts, publishedCommits>>

\* anchor ReclaimLease: packages/kboot-orm/kboot_orm.k:405-419@6cffc39
ReclaimLease ==
    /\ outboxStatus = "publishing"
    /\ IF outboxAttempts >= MaxAttempts
       THEN outboxStatus' = "dead_letter"
       ELSE outboxStatus' = "pending"
    /\ relayState' = [r \in Relays |-> IF relayState[r] = "holding" THEN "stale" ELSE relayState[r]]
    /\ UNCHANGED <<txOutcome, outboxEpoch, outboxAttempts, publishedCommits, relayEpoch, relayAttempts>>

\* anchor RelayCrash: model-only — relay process dies while holding or stale without acknowledging
RelayCrash(r) ==
    /\ relayState[r] \in {"holding", "stale"}
    /\ \E r2 \in Relays : r2 # r /\ relayState[r2] # "crashed"
    /\ relayState' = [relayState EXCEPT ![r] = "crashed"]
    /\ relayEpoch' = [relayEpoch EXCEPT ![r] = 0]
    /\ relayAttempts' = [relayAttempts EXCEPT ![r] = 0]
    /\ UNCHANGED <<txOutcome, outboxStatus, outboxEpoch, outboxAttempts, publishedCommits>>

\* anchor Done: model-only — absorbing state once rolled back or event reaches terminal published/dead_letter
Done ==
    /\ ( \/ txOutcome = "rolled_back"
         \/ (outboxStatus \in {"published", "dead_letter"} /\ \A r \in Relays : relayState[r] \in {"idle", "crashed"}) )
    /\ UNCHANGED vars

Next ==
    \/ CommitWithOutbox
    \/ RollbackTx
    \/ ReclaimLease
    \/ \E r \in Relays : ClaimOutbox(r) \/ PublishOk(r) \/ PublishFail(r) \/ RelayCrash(r)
    \/ Done

Spec == Init /\ [][Next]_vars

NoPhantomOutbox == (outboxStatus # "none") => (txOutcome = "committed")
PublishCommitAtMostOnce == publishedCommits <= 1
PublishedMatchesCount == (outboxStatus = "published") <=> (publishedCommits = 1)
AttemptsBounded == outboxAttempts <= MaxAttempts
====

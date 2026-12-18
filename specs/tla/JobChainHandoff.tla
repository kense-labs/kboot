---- MODULE JobChainHandoff ----
\* sync: 0ed4749
\* Promises:
\*  1. IdempotentCreation: Duplicate concurrent enqueue_unique calls with the same idempotency_key
\*     create at most one parent job row (parentRows <= 1).
\*  2. ChainOrderStrict: A chained child or grandchild never becomes pending/completed before its predecessor completes.
\*  3. NoPrematureChildOnParentFail: If the parent fails terminally, ALL downstream waiting_chain jobs cascade to failed.
\*  4. ChildNeverStranded: Completing a predecessor always releases its linked successor (including after DLQ replay).

EXTENDS Naturals

CONSTANTS Producers

\* anchor parentRows: kboot_queue.k:36@0ed4749
\* anchor parentStatus: kboot_queue.k:29@0ed4749
\* anchor childStatus: kboot_queue.k:35@0ed4749
\* anchor chainLinked: kboot_queue.k:35@0ed4749
\* anchor grandStatus: model-only — third-hop grandchild job in multi-hop chain (A -> B -> C)
\* anchor grandLinked: model-only — whether grandchild C is linked after child B
\* anchor replayed: model-only — bounds dead-letter replay to at most once for finite exploration
\* anchor childReplayBlocked: model-only — records Pass-3 rejection of independent replay of cascade-failed child
\* anchor claimedChainSnapshot: model-only — in-memory ClaimedJob.chain_next_id captured when ClaimParent ran
\* anchor producerDone: model-only — tracks whether each producer has attempted enqueue_unique
VARIABLES parentRows, parentStatus, childStatus, chainLinked, grandStatus, grandLinked,
          replayed, childReplayBlocked, claimedChainSnapshot, producerDone

vars == <<parentRows, parentStatus, childStatus, chainLinked, grandStatus, grandLinked,
          replayed, childReplayBlocked, claimedChainSnapshot, producerDone>>

Init ==
    /\ parentRows = 0
    /\ parentStatus = "none"
    /\ childStatus = "none"
    /\ chainLinked = FALSE
    /\ grandStatus = "none"
    /\ grandLinked = FALSE
    /\ replayed = FALSE
    /\ childReplayBlocked = FALSE
    /\ claimedChainSnapshot = FALSE
    /\ producerDone = [p \in Producers |-> FALSE]

\* anchor EnqueueUnique: kboot_queue.k:99-141@0ed4749
EnqueueUnique(p) ==
    /\ ~producerDone[p]
    /\ producerDone' = [producerDone EXCEPT ![p] = TRUE]
    /\ IF parentRows = 0
       THEN /\ parentRows' = 1
            /\ parentStatus' = "pending"
       ELSE /\ UNCHANGED <<parentRows, parentStatus>>
    /\ UNCHANGED <<childStatus, chainLinked, grandStatus, grandLinked, replayed, childReplayBlocked, claimedChainSnapshot>>

\* anchor AttachChainWhilePending: kboot_queue.k:144-188@0ed4749
AttachChainWhilePending ==
    /\ ~chainLinked
    /\ parentStatus = "pending"
    /\ childStatus' = "waiting_chain"
    /\ chainLinked' = TRUE
    /\ UNCHANGED <<parentRows, parentStatus, grandStatus, grandLinked, replayed, childReplayBlocked, claimedChainSnapshot, producerDone>>

\* anchor AttachChainWhileRunning: kboot_queue.k:144-188@0ed4749
AttachChainWhileRunning ==
    /\ ~chainLinked
    /\ parentStatus = "running"
    /\ childStatus' = "waiting_chain"
    /\ chainLinked' = TRUE
    /\ UNCHANGED <<parentRows, parentStatus, grandStatus, grandLinked, replayed, childReplayBlocked, claimedChainSnapshot, producerDone>>

\* anchor AttachGrandchild: model-only — attaches third hop C after child B while B is waiting_chain
AttachGrandchild ==
    /\ chainLinked
    /\ ~grandLinked
    /\ childStatus = "waiting_chain"
    /\ grandStatus' = "waiting_chain"
    /\ grandLinked' = TRUE
    /\ UNCHANGED <<parentRows, parentStatus, childStatus, chainLinked, replayed, childReplayBlocked, claimedChainSnapshot, producerDone>>

\* anchor ClaimParent: kboot_queue.k:289-311@0ed4749
ClaimParent ==
    /\ parentStatus = "pending"
    /\ parentStatus' = "running"
    /\ claimedChainSnapshot' = chainLinked
    /\ UNCHANGED <<parentRows, childStatus, chainLinked, grandStatus, grandLinked, replayed, childReplayBlocked, producerDone>>

\* anchor CompleteParent: kboot_queue.k:321-385@0ed4749
CompleteParent ==
    /\ parentStatus = "running"
    /\ parentStatus' = "completed"
    /\ childStatus' = IF chainLinked /\ childStatus = "waiting_chain" THEN "pending" ELSE childStatus
    /\ UNCHANGED <<parentRows, chainLinked, grandStatus, grandLinked, replayed, childReplayBlocked, claimedChainSnapshot, producerDone>>

\* anchor FailParent: kboot_queue.k:389-441@0ed4749
FailParent ==
    /\ parentStatus = "running"
    /\ parentStatus' = "failed"
    /\ childStatus' = IF chainLinked /\ childStatus = "waiting_chain" THEN "failed" ELSE childStatus
    /\ grandStatus' = IF grandLinked /\ grandStatus = "waiting_chain" THEN "failed" ELSE grandStatus
    /\ UNCHANGED <<parentRows, chainLinked, grandLinked, replayed, childReplayBlocked, claimedChainSnapshot, producerDone>>

\* anchor ReplayChildBlocked: model-only — Pass-3 blocks independent replay of cascade-failed child while parent is failed
ReplayChildBlocked ==
    /\ ~childReplayBlocked
    /\ parentStatus = "failed"
    /\ childStatus = "failed"
    /\ childReplayBlocked' = TRUE
    /\ UNCHANGED <<parentRows, parentStatus, childStatus, chainLinked, grandStatus, grandLinked,
                   replayed, claimedChainSnapshot, producerDone>>

\* anchor ReplayDeadLetter: model-only — replays failed parent and restores cascade-failed descendants to waiting_chain
ReplayDeadLetter ==
    /\ ~replayed
    /\ parentStatus = "failed"
    /\ replayed' = TRUE
    /\ parentStatus' = "pending"
    /\ childStatus' = IF chainLinked /\ childStatus = "failed" THEN "waiting_chain" ELSE childStatus
    /\ grandStatus' = IF grandLinked /\ grandStatus = "failed" THEN "waiting_chain" ELSE grandStatus
    /\ UNCHANGED <<parentRows, chainLinked, grandLinked, childReplayBlocked, claimedChainSnapshot, producerDone>>

\* anchor ClaimAndFinishChild: kboot_queue.k:289-385@0ed4749
ClaimAndFinishChild ==
    /\ childStatus = "pending"
    /\ childStatus' = "completed"
    /\ grandStatus' = IF grandLinked /\ grandStatus = "waiting_chain" THEN "pending" ELSE grandStatus
    /\ UNCHANGED <<parentRows, parentStatus, chainLinked, grandLinked, replayed, childReplayBlocked, claimedChainSnapshot, producerDone>>

\* anchor ClaimAndFinishGrandchild: model-only — executes third-hop grandchild after child completes
ClaimAndFinishGrandchild ==
    /\ grandStatus = "pending"
    /\ grandStatus' = "completed"
    /\ UNCHANGED <<parentRows, parentStatus, childStatus, chainLinked, grandLinked, replayed, childReplayBlocked, claimedChainSnapshot, producerDone>>

\* anchor Done: model-only — absorbing state once all producers ran and workflow settled
Done ==
    /\ \A p \in Producers : producerDone[p]
    /\ ( \/ (parentStatus = "failed" /\ childStatus \in {"none", "failed"} /\ grandStatus \in {"none", "failed"})
         \/ (parentStatus = "completed" /\ childStatus \in {"none", "completed"} /\ grandStatus \in {"none", "completed"}) )
    /\ UNCHANGED vars

Next ==
    \/ \E p \in Producers : EnqueueUnique(p)
    \/ AttachChainWhilePending
    \/ AttachChainWhileRunning
    \/ AttachGrandchild
    \/ ClaimParent
    \/ CompleteParent
    \/ FailParent
    \/ ReplayChildBlocked
    \/ ReplayDeadLetter
    \/ ClaimAndFinishChild
    \/ ClaimAndFinishGrandchild
    \/ Done

Spec == Init /\ [][Next]_vars

IdempotentCreation == parentRows <= 1
ChainOrderStrict ==
    /\ (childStatus \in {"pending", "running", "completed"}) => (parentStatus = "completed")
    /\ (grandStatus \in {"pending", "running", "completed"}) => (childStatus = "completed")
NoPrematureChildOnParentFail ==
    (parentStatus = "failed") => (childStatus \in {"none", "failed"} /\ grandStatus \in {"none", "failed"})
ChildNeverStranded ==
    /\ (parentStatus = "completed" /\ chainLinked) => (childStatus \in {"pending", "completed"})
    /\ (childStatus = "completed" /\ grandLinked) => (grandStatus \in {"pending", "completed"})
====

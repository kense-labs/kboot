---- MODULE JobChainHandoff ----
\* sync: 11d47d6
\* Promises:
\*  1. IdempotentCreation: Duplicate concurrent enqueue_unique calls with the same idempotency_key
\*     create at most one parent job row (parentRows <= 1).
\*  2. ChainOrderStrict: A chained child job never becomes pending, running, or completed
\*     before its parent job reaches completed.
\*  3. NoPrematureChildOnParentFail: If the parent job fails terminally, the chained child never executes.

EXTENDS Naturals

CONSTANTS Producers

\* anchor parentRows: kboot_queue.k:36@11d47d6
\* anchor parentStatus: kboot_queue.k:29@11d47d6
\* anchor childStatus: kboot_queue.k:35@11d47d6
\* anchor chainLinked: kboot_queue.k:35@11d47d6
\* anchor producerDone: model-only — tracks whether each producer has attempted enqueue_unique
VARIABLES parentRows, parentStatus, childStatus, chainLinked, producerDone

vars == <<parentRows, parentStatus, childStatus, chainLinked, producerDone>>

Init ==
    /\ parentRows = 0
    /\ parentStatus = "none"
    /\ childStatus = "none"
    /\ chainLinked = FALSE
    /\ producerDone = [p \in Producers |-> FALSE]

\* anchor EnqueueUnique: kboot_queue.k:114-156@11d47d6
EnqueueUnique(p) ==
    /\ ~producerDone[p]
    /\ producerDone' = [producerDone EXCEPT ![p] = TRUE]
    /\ IF parentRows = 0
       THEN /\ parentRows' = 1
            /\ parentStatus' = "pending"
       ELSE /\ UNCHANGED <<parentRows, parentStatus>>
    /\ UNCHANGED <<childStatus, chainLinked>>

\* anchor AttachChain: kboot_queue.k:159-203@11d47d6
AttachChain ==
    /\ ~chainLinked
    /\ parentStatus \in {"pending", "running"}
    /\ childStatus' = "waiting_chain"
    /\ chainLinked' = TRUE
    /\ UNCHANGED <<parentRows, parentStatus, producerDone>>

\* anchor ClaimParent: kboot_queue.k:304-367@11d47d6
ClaimParent ==
    /\ parentStatus = "pending"
    /\ parentStatus' = "running"
    /\ UNCHANGED <<parentRows, childStatus, chainLinked, producerDone>>

\* anchor CompleteParent: kboot_queue.k:387-443@11d47d6
CompleteParent ==
    /\ parentStatus = "running"
    /\ parentStatus' = "completed"
    /\ childStatus' = IF chainLinked /\ childStatus = "waiting_chain" THEN "pending" ELSE childStatus
    /\ UNCHANGED <<parentRows, chainLinked, producerDone>>

\* anchor FailParent: kboot_queue.k:446-498@11d47d6
FailParent ==
    /\ parentStatus = "running"
    /\ parentStatus' = "failed"
    /\ UNCHANGED <<parentRows, childStatus, chainLinked, producerDone>>

\* anchor ClaimAndFinishChild: kboot_queue.k:304-443@11d47d6
ClaimAndFinishChild ==
    /\ childStatus = "pending"
    /\ childStatus' = "completed"
    /\ UNCHANGED <<parentRows, parentStatus, chainLinked, producerDone>>

\* anchor Done: model-only — absorbing state once all producers ran and workflow settled
Done ==
    /\ \A p \in Producers : producerDone[p]
    /\ ( \/ (parentStatus = "failed")
         \/ (parentStatus = "completed" /\ childStatus \in {"none", "completed"}) )
    /\ UNCHANGED vars

Next ==
    \/ \E p \in Producers : EnqueueUnique(p)
    \/ AttachChain
    \/ ClaimParent
    \/ CompleteParent
    \/ FailParent
    \/ ClaimAndFinishChild
    \/ Done

Spec == Init /\ [][Next]_vars

IdempotentCreation == parentRows <= 1
ChainOrderStrict == (childStatus \in {"pending", "running", "completed"}) => (parentStatus = "completed")
NoPrematureChildOnParentFail == (parentStatus = "failed") => (childStatus \in {"none", "waiting_chain"})
====

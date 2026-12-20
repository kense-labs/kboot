---- MODULE WorkflowBudgetCancel ----
\* sync: e4bd4c6
\* Promises:
\*  1. SpentNeverExceedsBudget: Total spent budget units never exceed MaxBudget even under retries.
\*  2. StepChargedAtMostOnce: Crash replay of an already-charged step never double-charges budget.
\*  3. NoChargeAfterCancelOrRevoke: Once cancelled or policy_epoch-revoked, zero additional units are charged.
\*  4. SpentMatchesCommittedSteps: spentUnits always equals the exact sum of committed step charges.

EXTENDS Naturals, FiniteSets

CONSTANTS Steps, StepCost, MaxBudget

\* anchor spentUnits: kboot_workflow.k:700@e4bd4c6
\* anchor cancelled: kboot_workflow.k:702@e4bd4c6
\* anchor guardEpoch: kboot_workflow.k:701@e4bd4c6
\* anchor currentEpoch: model-only — live KPolicy authorization epoch (incremented on tool revocation)
\* anchor stepCharged: kboot_workflow.k:707-712@e4bd4c6
\* anchor stepChargeCount: model-only — total committed charge deductions per step
\* anchor replayTried: model-only — bounds idempotent step replay checks per step
\* anchor exhaustedTried: model-only — tracks budget exhaustion rejection path
\* anchor stoppedTried: model-only — tracks post-cancel/post-revoke rejection path
\* anchor chargedAfterStop: model-only — safety latch set if any new charge commits after cancel/revoke
VARIABLES spentUnits, cancelled, guardEpoch, currentEpoch,
          stepCharged, stepChargeCount,
          replayTried, exhaustedTried, stoppedTried, chargedAfterStop

vars == <<spentUnits, cancelled, guardEpoch, currentEpoch,
          stepCharged, stepChargeCount,
          replayTried, exhaustedTried, stoppedTried, chargedAfterStop>>

Init ==
    /\ spentUnits = 0
    /\ cancelled = FALSE
    /\ guardEpoch = 1
    /\ currentEpoch = 1
    /\ stepCharged = [s \in Steps |-> FALSE]
    /\ stepChargeCount = [s \in Steps |-> 0]
    /\ replayTried = [s \in Steps |-> FALSE]
    /\ exhaustedTried = FALSE
    /\ stoppedTried = FALSE
    /\ chargedAfterStop = FALSE

\* anchor ChargeFreshStep: kboot_workflow.k:741-835@e4bd4c6
ChargeFreshStep(s) ==
    /\ ~stepCharged[s]
    /\ ~cancelled
    /\ currentEpoch <= guardEpoch
    /\ spentUnits + StepCost <= MaxBudget
    /\ stepCharged' = [stepCharged EXCEPT ![s] = TRUE]
    /\ stepChargeCount' = [stepChargeCount EXCEPT ![s] = stepChargeCount[s] + 1]
    /\ spentUnits' = spentUnits + StepCost
    /\ chargedAfterStop' = (chargedAfterStop \/ cancelled \/ currentEpoch > guardEpoch)
    /\ UNCHANGED <<cancelled, guardEpoch, currentEpoch, replayTried, exhaustedTried, stoppedTried>>

\* anchor ReplayChargedStep: kboot_workflow.k:752-764@e4bd4c6
ReplayChargedStep(s) ==
    /\ stepCharged[s]
    /\ ~replayTried[s]
    /\ replayTried' = [replayTried EXCEPT ![s] = TRUE]
    /\ UNCHANGED <<spentUnits, cancelled, guardEpoch, currentEpoch, stepCharged, stepChargeCount, exhaustedTried, stoppedTried, chargedAfterStop>>

\* anchor RejectExhausted: kboot_workflow.k:791-794@e4bd4c6
RejectExhausted(s) ==
    /\ ~stepCharged[s]
    /\ ~cancelled
    /\ currentEpoch <= guardEpoch
    /\ spentUnits + StepCost > MaxBudget
    /\ ~exhaustedTried
    /\ exhaustedTried' = TRUE
    /\ UNCHANGED <<spentUnits, cancelled, guardEpoch, currentEpoch, stepCharged, stepChargeCount, replayTried, stoppedTried, chargedAfterStop>>

\* anchor CancelWorkflow: kboot_workflow.k:839-870@e4bd4c6
CancelWorkflow ==
    /\ ~cancelled
    /\ cancelled' = TRUE
    /\ UNCHANGED <<spentUnits, guardEpoch, currentEpoch, stepCharged, stepChargeCount, replayTried, exhaustedTried, stoppedTried, chargedAfterStop>>

\* anchor RevokeToolPolicy: model-only — external KPolicy bumps policy_epoch on actor/tool revocation
RevokeToolPolicy ==
    /\ currentEpoch = guardEpoch
    /\ currentEpoch' = guardEpoch + 1
    /\ UNCHANGED <<spentUnits, cancelled, guardEpoch, stepCharged, stepChargeCount, replayTried, exhaustedTried, stoppedTried, chargedAfterStop>>

\* anchor RejectCancelledOrRevoked: kboot_workflow.k:783-790@e4bd4c6
RejectCancelledOrRevoked(s) ==
    /\ ~stepCharged[s]
    /\ (cancelled \/ currentEpoch > guardEpoch)
    /\ ~stoppedTried
    /\ stoppedTried' = TRUE
    /\ UNCHANGED <<spentUnits, cancelled, guardEpoch, currentEpoch, stepCharged, stepChargeCount, replayTried, exhaustedTried, chargedAfterStop>>

\* anchor Done: model-only — absorbing state once stopped or budget reached / all steps charged
Done ==
    /\ ( \/ ((cancelled \/ currentEpoch > guardEpoch) /\ (stoppedTried \/ \A s \in Steps : stepCharged[s]))
         \/ (spentUnits + StepCost > MaxBudget /\ (exhaustedTried \/ \A s \in Steps : stepCharged[s]))
         \/ (\A s \in Steps : stepCharged[s]) )
    /\ UNCHANGED vars

Next ==
    \/ \E s \in Steps :
        \/ ChargeFreshStep(s)
        \/ ReplayChargedStep(s)
        \/ RejectExhausted(s)
        \/ RejectCancelledOrRevoked(s)
    \/ CancelWorkflow
    \/ RevokeToolPolicy
    \/ Done

Spec == Init /\ [][Next]_vars

SpentNeverExceedsBudget == spentUnits <= MaxBudget
StepChargedAtMostOnce == \A s \in Steps : stepChargeCount[s] <= 1
NoChargeAfterCancelOrRevoke == ~chargedAfterStop
SpentMatchesCommittedSteps == spentUnits = Cardinality({s \in Steps : stepCharged[s]}) * StepCost

====

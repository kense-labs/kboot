---- MODULE WorkflowSignal ----
\* sync: 6cffc39
\* Promises:
\*  1. NoLostWakeup: Workflow is never parked in waiting_signal while an unconsumed signal exists.
\*  2. ConsumeAtMostOnce: The workflow signal step consumes at most one signal across all replays.
\*  3. CompensationPreserved: Once a completed step is compensated, replay/save never clears it.
\*  4. TerminalImmutable: Once completed or failed, workflow status never changes to another status.

EXTENDS Naturals

CONSTANTS MaxSignals

\* anchor wfStatus: packages/kboot-workflow/kboot_workflow.k:20@6cffc39
\* anchor sigSent: packages/kboot-workflow/kboot_workflow.k:41@6cffc39
\* anchor sigUnconsumed: packages/kboot-workflow/kboot_workflow.k:46@6cffc39
\* anchor sigConsumedCount: packages/kboot-workflow/kboot_workflow.k:46@6cffc39
\* anchor stepMemoized: packages/kboot-workflow/kboot_workflow.k:34@6cffc39
\* anchor stepCompensated: packages/kboot-workflow/kboot_workflow.k:36@6cffc39
\* anchor everCompleted: model-only — records whether workflow ever committed completed
\* anchor everFailed: model-only — records whether workflow ever committed failed
\* anchor everCompensated: model-only — records whether step was ever compensated
VARIABLES wfStatus, sigSent, sigUnconsumed, sigConsumedCount,
          stepMemoized, stepCompensated, everCompleted, everFailed, everCompensated

vars == <<wfStatus, sigSent, sigUnconsumed, sigConsumedCount,
          stepMemoized, stepCompensated, everCompleted, everFailed, everCompensated>>

Init ==
    /\ wfStatus = "running"
    /\ sigSent = 0
    /\ sigUnconsumed = 0
    /\ sigConsumedCount = 0
    /\ stepMemoized = FALSE
    /\ stepCompensated = FALSE
    /\ everCompleted = FALSE
    /\ everFailed = FALSE
    /\ everCompensated = FALSE

\* anchor DeliverSignal: packages/kboot-workflow/kboot_workflow.k:152-193@6cffc39
DeliverSignal ==
    /\ sigSent < MaxSignals
    /\ sigSent' = sigSent + 1
    /\ sigUnconsumed' = sigUnconsumed + 1
    /\ wfStatus' = IF wfStatus = "waiting_signal" THEN "running" ELSE wfStatus
    /\ UNCHANGED <<sigConsumedCount, stepMemoized, stepCompensated, everCompleted, everFailed, everCompensated>>

\* anchor WaitSignal: packages/kboot-workflow/kboot_workflow.k:199-277@6cffc39
WaitSignal ==
    /\ wfStatus = "running"
    /\ IF stepMemoized
       THEN /\ UNCHANGED vars
       ELSE IF sigUnconsumed > 0
            THEN /\ sigUnconsumed' = sigUnconsumed - 1
                 /\ sigConsumedCount' = sigConsumedCount + 1
                 /\ stepMemoized' = TRUE
                 /\ wfStatus' = "running"
                 /\ UNCHANGED <<sigSent, stepCompensated, everCompleted, everFailed, everCompensated>>
            ELSE /\ wfStatus' = "waiting_signal"
                 /\ UNCHANGED <<sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, stepCompensated, everCompleted, everFailed, everCompensated>>

\* anchor MarkCompensated: packages/kboot-workflow/kboot_workflow.k:139-148@6cffc39
MarkCompensated ==
    /\ stepMemoized
    /\ ~stepCompensated
    /\ stepCompensated' = TRUE
    /\ everCompensated' = TRUE
    /\ UNCHANGED <<wfStatus, sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, everCompleted, everFailed>>

\* anchor SaveStepGuard: packages/kboot-workflow/kboot_workflow.k:95-118@6cffc39
SaveStepGuard ==
    /\ stepMemoized
    /\ stepCompensated' = IF stepMemoized THEN stepCompensated ELSE FALSE
    /\ UNCHANGED <<wfStatus, sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, everCompleted, everFailed, everCompensated>>

\* anchor CompleteWf: packages/kboot-workflow/kboot_workflow.k:323-339@6cffc39
CompleteWf ==
    /\ wfStatus = "running"
    /\ stepMemoized
    /\ wfStatus' = "completed"
    /\ everCompleted' = TRUE
    /\ UNCHANGED <<sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, stepCompensated, everFailed, everCompensated>>

\* anchor FailWf: packages/kboot-workflow/kboot_workflow.k:341-357@6cffc39
FailWf ==
    /\ wfStatus \notin {"completed", "failed"}
    /\ wfStatus' = "failed"
    /\ everFailed' = TRUE
    /\ UNCHANGED <<sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, stepCompensated, everCompleted, everCompensated>>

\* anchor Done: model-only — absorbing state once workflow is terminal and signals exhausted
Done ==
    /\ wfStatus \in {"completed", "failed"}
    /\ sigSent = MaxSignals
    /\ UNCHANGED vars

Next ==
    \/ DeliverSignal
    \/ WaitSignal
    \/ MarkCompensated
    \/ SaveStepGuard
    \/ CompleteWf
    \/ FailWf
    \/ Done

Spec == Init /\ [][Next]_vars

NoLostWakeup == (wfStatus = "waiting_signal") => (sigUnconsumed = 0)
ConsumeAtMostOnce == sigConsumedCount <= 1
CompensationPreserved == everCompensated => (stepCompensated /\ stepMemoized)
TerminalImmutable ==
    /\ ~(everCompleted /\ everFailed)
    /\ (everCompleted => wfStatus = "completed")
    /\ (everFailed => wfStatus = "failed")
====

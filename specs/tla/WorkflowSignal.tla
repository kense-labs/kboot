---- MODULE WorkflowSignal ----
\* sync: 6cffc39
\* Promises:
\*  1. NoLostWakeup: Workflow is never parked in waiting_signal while an unconsumed signal exists.
\*  2. ConsumeAtMostOnce: The workflow signal step consumes at most one signal across all replays.
\*  3. CompensationPreserved: Once a completed step is compensated, replay/save never clears it.
\*  4. TerminalImmutable: Once completed or failed, workflow status never changes and terminal wait never consumes signals.
\*  5. SleepWakeConsistent: Workflow is never sleeping once its durable sleep step is completed.
\*  6. NoCompleteAfterCompensation: Once a Saga step is compensated, the workflow never commits completed.

EXTENDS Naturals

CONSTANTS MaxSignals

\* anchor wfStatus: packages/kboot-workflow/kboot_workflow.k:20@6cffc39
\* anchor sigSent: packages/kboot-workflow/kboot_workflow.k:41@6cffc39
\* anchor sigUnconsumed: packages/kboot-workflow/kboot_workflow.k:46@6cffc39
\* anchor sigConsumedCount: packages/kboot-workflow/kboot_workflow.k:46@6cffc39
\* anchor stepMemoized: packages/kboot-workflow/kboot_workflow.k:34@6cffc39
\* anchor stepCompensated: packages/kboot-workflow/kboot_workflow.k:36@6cffc39
\* anchor sleepDone: model-only — models durable wf_sleep checkpoint completion & direct wake to running
\* anchor everCompleted: model-only — records whether workflow ever committed completed
\* anchor everFailed: model-only — records whether workflow ever committed failed
\* anchor everCompensated: model-only — records whether step was ever compensated
\* anchor stepSaveCount: model-only — bounds idempotent step re-save attempts after memoization
\* anchor terminalWaitRejected: model-only — records Pass-3 rejection of WaitSignal on terminal workflow
\* anchor sleepWoken: model-only — models wf_wake_due_sleepers waking a sleeping workflow to running before replay
VARIABLES wfStatus, sigSent, sigUnconsumed, sigConsumedCount,
          stepMemoized, stepCompensated, sleepDone, everCompleted, everFailed, everCompensated,
          stepSaveCount, terminalWaitRejected, sleepWoken

vars == <<wfStatus, sigSent, sigUnconsumed, sigConsumedCount,
          stepMemoized, stepCompensated, sleepDone, everCompleted, everFailed, everCompensated,
          stepSaveCount, terminalWaitRejected, sleepWoken>>

Init ==
    /\ wfStatus = "running"
    /\ sigSent = 0
    /\ sigUnconsumed = 0
    /\ sigConsumedCount = 0
    /\ stepMemoized = FALSE
    /\ stepCompensated = FALSE
    /\ sleepDone = FALSE
    /\ everCompleted = FALSE
    /\ everFailed = FALSE
    /\ everCompensated = FALSE
    /\ stepSaveCount = 0
    /\ terminalWaitRejected = FALSE
    /\ sleepWoken = FALSE

\* anchor DeliverSignal: packages/kboot-workflow/kboot_workflow.k:152-193@6cffc39
DeliverSignal ==
    /\ sigSent < MaxSignals
    /\ sigSent' = sigSent + 1
    /\ sigUnconsumed' = sigUnconsumed + 1
    /\ wfStatus' = IF wfStatus = "waiting_signal" THEN "running" ELSE wfStatus
    /\ UNCHANGED <<sigConsumedCount, stepMemoized, stepCompensated, sleepDone, everCompleted, everFailed, everCompensated,
                   stepSaveCount, terminalWaitRejected, sleepWoken>>

\* anchor WaitSignal: packages/kboot-workflow/kboot_workflow.k:199-277@6cffc39
WaitSignal ==
    /\ wfStatus = "running"
    /\ ~stepMemoized
    /\ IF sigUnconsumed > 0
       THEN /\ sigUnconsumed' = sigUnconsumed - 1
            /\ sigConsumedCount' = sigConsumedCount + 1
            /\ stepMemoized' = TRUE
            /\ wfStatus' = "running"
            /\ UNCHANGED <<sigSent, stepCompensated, sleepDone, everCompleted, everFailed, everCompensated,
                           stepSaveCount, terminalWaitRejected, sleepWoken>>
       ELSE /\ wfStatus' = "waiting_signal"
            /\ UNCHANGED <<sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, stepCompensated, sleepDone,
                           everCompleted, everFailed, everCompensated, stepSaveCount, terminalWaitRejected, sleepWoken>>

\* anchor TerminalWaitRejected: model-only — Pass-3 rejects wf_wait_signal_checked on terminal workflow without consuming signals
TerminalWaitRejected ==
    /\ wfStatus \in {"completed", "failed"}
    /\ sigUnconsumed > 0
    /\ ~terminalWaitRejected
    /\ terminalWaitRejected' = TRUE
    /\ UNCHANGED <<wfStatus, sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, stepCompensated,
                   sleepDone, everCompleted, everFailed, everCompensated, stepSaveCount, sleepWoken>>

\* anchor SleepPark: model-only — wf_sleep parks workflow in sleeping until target_wake
SleepPark ==
    /\ wfStatus = "running"
    /\ ~sleepDone
    /\ ~sleepWoken
    /\ wfStatus' = "sleeping"
    /\ UNCHANGED <<sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, stepCompensated, sleepDone,
                   everCompleted, everFailed, everCompensated, stepSaveCount, terminalWaitRejected, sleepWoken>>

\* anchor WakeDueSleepers: model-only — wf_wake_due_sleepers sweeps sleeping workflow back to running
WakeDueSleepers ==
    /\ wfStatus = "sleeping"
    /\ ~sleepDone
    /\ ~sleepWoken
    /\ wfStatus' = "running"
    /\ sleepWoken' = TRUE
    /\ UNCHANGED <<sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, stepCompensated, sleepDone,
                   everCompleted, everFailed, everCompensated, stepSaveCount, terminalWaitRejected>>

\* anchor SleepDirectWake: model-only — wf_sleep direct wake or post-sweep replay completes sleep checkpoint
SleepDirectWake ==
    /\ (wfStatus = "sleeping" \/ (wfStatus = "running" /\ sleepWoken))
    /\ ~sleepDone
    /\ wfStatus' = "running"
    /\ sleepDone' = TRUE
    /\ UNCHANGED <<sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, stepCompensated,
                   everCompleted, everFailed, everCompensated, stepSaveCount, terminalWaitRejected, sleepWoken>>

\* anchor MarkCompensated: packages/kboot-workflow/kboot_workflow.k:139-148@6cffc39
MarkCompensated ==
    /\ wfStatus \notin {"completed", "failed"}
    /\ stepMemoized
    /\ ~stepCompensated
    /\ stepCompensated' = TRUE
    /\ everCompensated' = TRUE
    /\ UNCHANGED <<wfStatus, sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, sleepDone,
                   everCompleted, everFailed, stepSaveCount, terminalWaitRejected, sleepWoken>>

\* anchor SaveStepGuard: packages/kboot-workflow/kboot_workflow.k:95-118@6cffc39
SaveStepGuard ==
    /\ stepMemoized
    /\ stepSaveCount < 1
    /\ stepSaveCount' = stepSaveCount + 1
    /\ stepCompensated' = stepCompensated
    /\ UNCHANGED <<wfStatus, sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, sleepDone,
                   everCompleted, everFailed, everCompensated, terminalWaitRejected, sleepWoken>>

\* anchor CompleteWf: packages/kboot-workflow/kboot_workflow.k:323-339@6cffc39
CompleteWf ==
    /\ wfStatus = "running"
    /\ stepMemoized
    /\ ~stepCompensated
    /\ wfStatus' = "completed"
    /\ everCompleted' = TRUE
    /\ UNCHANGED <<sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, stepCompensated, sleepDone,
                   everFailed, everCompensated, stepSaveCount, terminalWaitRejected, sleepWoken>>

\* anchor FailWf: packages/kboot-workflow/kboot_workflow.k:341-357@6cffc39
FailWf ==
    /\ wfStatus \notin {"completed", "failed"}
    /\ wfStatus' = "failed"
    /\ everFailed' = TRUE
    /\ UNCHANGED <<sigSent, sigUnconsumed, sigConsumedCount, stepMemoized, stepCompensated, sleepDone,
                   everCompleted, everCompensated, stepSaveCount, terminalWaitRejected, sleepWoken>>

\* anchor Done: model-only — absorbing state once workflow is terminal and signals exhausted
Done ==
    /\ wfStatus \in {"completed", "failed"}
    /\ sigSent = MaxSignals
    /\ UNCHANGED vars

Next ==
    \/ DeliverSignal
    \/ WaitSignal
    \/ TerminalWaitRejected
    \/ SleepPark
    \/ WakeDueSleepers
    \/ SleepDirectWake
    \/ MarkCompensated
    \/ SaveStepGuard
    \/ CompleteWf
    \/ FailWf
    \/ Done

Spec == Init /\ [][Next]_vars

NoLostWakeup == (wfStatus = "waiting_signal") => (sigUnconsumed = 0)
ConsumeAtMostOnce == sigConsumedCount <= 1
CompensationPreserved == everCompensated => (stepCompensated /\ stepMemoized)
SleepWakeConsistent == (wfStatus = "sleeping") => ~sleepDone
NoCompleteAfterCompensation == everCompensated => ~everCompleted
TerminalImmutable ==
    /\ ~(everCompleted /\ everFailed)
    /\ (everCompleted => wfStatus = "completed")
    /\ (everFailed => wfStatus = "failed")
====

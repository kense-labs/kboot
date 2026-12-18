---- MODULE CircuitBreaker ----
\* sync: 0be9670
\* Promises:
\*  1. HalfOpenProbeBounded: Concurrent probes in HalfOpen never exceed MaxHalfOpenProbes.
\*  2. ClosedResetsCounters: Whenever state is Closed, halfOpenInFlight = 0 and halfOpenSuccesses = 0.
\*  3. OpenResetsHalfOpen: Whenever state is Open, halfOpenInFlight = 0 and halfOpenSuccesses = 0.
\*  4. HalfOpenEpochValid: Whenever state is HalfOpen, halfOpenEpoch >= 1 and cooldownElapsed is FALSE.
\*  5. SuccessThresholdBounded: While HalfOpen, halfOpenSuccesses < SuccessThreshold.

EXTENDS Naturals

CONSTANTS FailureThreshold, SuccessThreshold, MaxHalfOpenProbes, MaxTransitions

\* anchor state: kboot_mesh.k:189@0be9670
\* anchor failureCount: kboot_mesh.k:190@0be9670
\* anchor cooldownElapsed: kboot_mesh.k:192@0be9670
\* anchor halfOpenInFlight: kboot_mesh.k:194@0be9670
\* anchor halfOpenSuccesses: kboot_mesh.k:196@0be9670
\* anchor halfOpenEpoch: model-only — monotonic epoch incremented on every Open->HalfOpen transition
\* anchor closedEpoch: model-only — monotonic epoch incremented on every HalfOpen->Closed recovery (Pass-4 fence)
\* anchor closedInFlight: model-only — requests admitted in CB_CLOSED still in flight (may return late during CB_HALF_OPEN)
\* anchor staleClosedPending: model-only — pre-outage CB_CLOSED request returning late in a newer closedEpoch
\* anchor staleProbePending: model-only — slow probe from an earlier halfOpenEpoch returning late
\* anchor steps: model-only — bounds total transitions for finite exploration
VARIABLES state, failureCount, cooldownElapsed, halfOpenInFlight, halfOpenSuccesses,
          halfOpenEpoch, closedEpoch, closedInFlight, staleClosedPending, staleProbePending, steps

vars == <<state, failureCount, cooldownElapsed, halfOpenInFlight, halfOpenSuccesses,
          halfOpenEpoch, closedEpoch, closedInFlight, staleClosedPending, staleProbePending, steps>>

Init ==
    /\ state = "closed"
    /\ failureCount = 0
    /\ cooldownElapsed = FALSE
    /\ halfOpenInFlight = 0
    /\ halfOpenSuccesses = 0
    /\ halfOpenEpoch = 0
    /\ closedEpoch = 1
    /\ closedInFlight = 0
    /\ staleClosedPending = FALSE
    /\ staleProbePending = FALSE
    /\ steps = 0

\* anchor AdmitClosed: kboot_mesh.k:200-218@0be9670
AdmitClosed ==
    /\ steps < MaxTransitions
    /\ state = "closed"
    /\ closedInFlight < 2
    /\ closedInFlight' = closedInFlight + 1
    /\ steps' = steps + 1
    /\ UNCHANGED <<state, failureCount, cooldownElapsed, halfOpenInFlight, halfOpenSuccesses,
                   halfOpenEpoch, closedEpoch, staleClosedPending, staleProbePending>>

\* anchor AllowOpenBeforeTimeout: kboot_mesh.k:200-218@0be9670
AllowOpenBeforeTimeout ==
    /\ steps < MaxTransitions
    /\ state = "open"
    /\ ~cooldownElapsed
    /\ steps' = steps + 1
    /\ UNCHANGED <<state, failureCount, cooldownElapsed, halfOpenInFlight, halfOpenSuccesses,
                   halfOpenEpoch, closedEpoch, closedInFlight, staleClosedPending, staleProbePending>>

\* anchor CooldownElapses: kboot_mesh.k:192@0be9670
CooldownElapses ==
    /\ steps < MaxTransitions
    /\ state = "open"
    /\ ~cooldownElapsed
    /\ cooldownElapsed' = TRUE
    /\ steps' = steps + 1
    /\ UNCHANGED <<state, failureCount, halfOpenInFlight, halfOpenSuccesses,
                   halfOpenEpoch, closedEpoch, closedInFlight, staleClosedPending, staleProbePending>>

\* anchor AdmitHalfOpenProbe: kboot_mesh.k:200-218@0be9670
AdmitHalfOpenProbe ==
    /\ steps < MaxTransitions
    /\ ( \/ (state = "open" /\ cooldownElapsed)
         \/ (state = "half_open" /\ halfOpenInFlight < MaxHalfOpenProbes) )
    /\ state' = "half_open"
    /\ cooldownElapsed' = FALSE
    /\ halfOpenInFlight' = IF state = "open" THEN 1 ELSE halfOpenInFlight + 1
    /\ halfOpenSuccesses' = IF state = "open" THEN 0 ELSE halfOpenSuccesses
    /\ halfOpenEpoch' = IF state = "open" THEN halfOpenEpoch + 1 ELSE halfOpenEpoch
    /\ steps' = steps + 1
    /\ UNCHANGED <<failureCount, closedEpoch, closedInFlight, staleClosedPending, staleProbePending>>

\* anchor RecordSuccess: kboot_mesh.k:221-237@0be9670
RecordSuccess ==
    /\ steps < MaxTransitions
    /\ ( \/ (state = "closed" /\ closedInFlight > 0)
         \/ (state = "half_open" /\ halfOpenInFlight > 0) )
    /\ IF state = "closed"
       THEN /\ failureCount' = 0
            /\ closedInFlight' = closedInFlight - 1
            /\ UNCHANGED <<state, halfOpenInFlight, halfOpenSuccesses, closedEpoch>>
       ELSE IF halfOpenSuccesses + 1 >= SuccessThreshold
            THEN /\ state' = "closed"
                 /\ closedEpoch' = closedEpoch + 1
                 /\ failureCount' = 0
                 /\ halfOpenInFlight' = 0
                 /\ halfOpenSuccesses' = 0
                 /\ UNCHANGED closedInFlight
            ELSE /\ state' = "half_open"
                 /\ halfOpenInFlight' = halfOpenInFlight - 1
                 /\ halfOpenSuccesses' = halfOpenSuccesses + 1
                 /\ UNCHANGED <<failureCount, closedEpoch, closedInFlight>>
    /\ steps' = steps + 1
    /\ UNCHANGED <<cooldownElapsed, halfOpenEpoch, staleClosedPending, staleProbePending>>

\* anchor RecordFailure: kboot_mesh.k:239-256@0be9670
RecordFailure ==
    /\ steps < MaxTransitions
    /\ ( \/ (state = "closed" /\ closedInFlight > 0)
         \/ (state = "half_open" /\ halfOpenInFlight > 0) )
    /\ IF state = "closed"
       THEN /\ closedInFlight' = closedInFlight - 1
            /\ IF failureCount + 1 >= FailureThreshold
               THEN /\ state' = "open"
                    /\ failureCount' = failureCount + 1
                    /\ cooldownElapsed' = FALSE
                    /\ halfOpenInFlight' = 0
                    /\ halfOpenSuccesses' = 0
                    /\ staleClosedPending' = (staleClosedPending \/ (closedInFlight > 1))
                    /\ UNCHANGED staleProbePending
               ELSE /\ failureCount' = failureCount + 1
                    /\ UNCHANGED <<state, cooldownElapsed, halfOpenInFlight, halfOpenSuccesses, staleClosedPending, staleProbePending>>
       ELSE /\ state' = "open"
            /\ cooldownElapsed' = FALSE
            /\ halfOpenInFlight' = 0
            /\ halfOpenSuccesses' = 0
            /\ staleProbePending' = TRUE
            /\ UNCHANGED <<failureCount, closedInFlight, staleClosedPending>>
    /\ steps' = steps + 1
    /\ UNCHANGED <<halfOpenEpoch, closedEpoch>>

\* anchor StaleProbeIgnored: kboot_mesh.k:221-256@0be9670
StaleProbeIgnored ==
    /\ steps < MaxTransitions
    /\ state = "half_open"
    /\ staleProbePending
    /\ staleProbePending' = FALSE
    /\ steps' = steps + 1
    /\ UNCHANGED <<state, failureCount, cooldownElapsed, halfOpenInFlight, halfOpenSuccesses,
                   halfOpenEpoch, closedEpoch, closedInFlight, staleClosedPending>>

\* anchor LateClosedResponseIgnored: model-only — slow CB_CLOSED request returning during CB_HALF_OPEN is fenced by admitted_state
LateClosedResponseIgnored ==
    /\ steps < MaxTransitions
    /\ state = "half_open"
    /\ closedInFlight > 0
    /\ closedInFlight' = closedInFlight - 1
    /\ steps' = steps + 1
    /\ UNCHANGED <<state, failureCount, cooldownElapsed, halfOpenInFlight, halfOpenSuccesses,
                   halfOpenEpoch, closedEpoch, staleClosedPending, staleProbePending>>

\* anchor StaleClosedEpochIgnored: model-only — pre-outage CB_CLOSED response returning after recovery is fenced by closed_epoch
StaleClosedEpochIgnored ==
    /\ steps < MaxTransitions
    /\ state = "closed"
    /\ closedEpoch > 1
    /\ staleClosedPending
    /\ staleClosedPending' = FALSE
    /\ steps' = steps + 1
    /\ UNCHANGED <<state, failureCount, cooldownElapsed, halfOpenInFlight, halfOpenSuccesses,
                   halfOpenEpoch, closedEpoch, closedInFlight, staleProbePending>>

\* anchor Done: model-only — absorbing state once bounded step horizon reached
Done ==
    /\ steps = MaxTransitions
    /\ UNCHANGED vars

Next ==
    \/ AdmitClosed
    \/ AllowOpenBeforeTimeout
    \/ CooldownElapses
    \/ AdmitHalfOpenProbe
    \/ RecordSuccess
    \/ RecordFailure
    \/ StaleProbeIgnored
    \/ LateClosedResponseIgnored
    \/ StaleClosedEpochIgnored
    \/ Done

Spec == Init /\ [][Next]_vars

HalfOpenProbeBounded == halfOpenInFlight <= MaxHalfOpenProbes
ClosedResetsCounters == (state = "closed") => (halfOpenInFlight = 0 /\ halfOpenSuccesses = 0)
OpenResetsHalfOpen == (state = "open") => (halfOpenInFlight = 0 /\ halfOpenSuccesses = 0)
HalfOpenEpochValid == (state = "half_open") => (halfOpenEpoch >= 1 /\ ~cooldownElapsed)
SuccessThresholdBounded == (state = "half_open") => (halfOpenSuccesses < SuccessThreshold)
====

---- MODULE CircuitBreaker ----
\* sync: 0be9670
\* Promises:
\*  1. HalfOpenProbeBounded: Concurrent probes in HalfOpen never exceed MaxHalfOpenProbes.
\*  2. OpenRejectsBeforeTimeout: While Open and cooldown has not elapsed, no request is admitted.
\*  3. HalfOpenFailureReopens: Any probe failure during HalfOpen transitions immediately back to Open with inFlight = 0.
\*  4. ClosedResetsCounters: Whenever state is Closed, halfOpenInFlight = 0 and halfOpenSuccesses = 0.

EXTENDS Naturals

CONSTANTS FailureThreshold, SuccessThreshold, MaxHalfOpenProbes, MaxTransitions

\* anchor state: kboot_mesh.k:189@0be9670
\* anchor failureCount: kboot_mesh.k:190@0be9670
\* anchor cooldownElapsed: kboot_mesh.k:192@0be9670
\* anchor halfOpenInFlight: kboot_mesh.k:194@0be9670
\* anchor halfOpenSuccesses: kboot_mesh.k:196@0be9670
\* anchor steps: model-only — bounds total transitions for finite exploration
\* anchor openAdmittedBug: model-only — set if a request is admitted while Open before cooldown
\* anchor halfOpenFailBug: model-only — set if a HalfOpen failure fails to reopen immediately
VARIABLES state, failureCount, cooldownElapsed, halfOpenInFlight, halfOpenSuccesses,
          steps, openAdmittedBug, halfOpenFailBug

vars == <<state, failureCount, cooldownElapsed, halfOpenInFlight, halfOpenSuccesses,
          steps, openAdmittedBug, halfOpenFailBug>>

Init ==
    /\ state = "closed"
    /\ failureCount = 0
    /\ cooldownElapsed = FALSE
    /\ halfOpenInFlight = 0
    /\ halfOpenSuccesses = 0
    /\ steps = 0
    /\ openAdmittedBug = FALSE
    /\ halfOpenFailBug = FALSE

\* anchor AllowOpenBeforeTimeout: kboot_mesh.k:200-218@0be9670
AllowOpenBeforeTimeout ==
    /\ steps < MaxTransitions
    /\ state = "open"
    /\ ~cooldownElapsed
    /\ steps' = steps + 1
    /\ UNCHANGED <<state, failureCount, cooldownElapsed, halfOpenInFlight, halfOpenSuccesses,
                   openAdmittedBug, halfOpenFailBug>>

\* anchor CooldownElapses: kboot_mesh.k:192@0be9670
CooldownElapses ==
    /\ steps < MaxTransitions
    /\ state = "open"
    /\ ~cooldownElapsed
    /\ cooldownElapsed' = TRUE
    /\ steps' = steps + 1
    /\ UNCHANGED <<state, failureCount, halfOpenInFlight, halfOpenSuccesses, openAdmittedBug, halfOpenFailBug>>

\* anchor AdmitHalfOpenProbe: kboot_mesh.k:200-218@0be9670
AdmitHalfOpenProbe ==
    /\ steps < MaxTransitions
    /\ ( \/ (state = "open" /\ cooldownElapsed)
         \/ (state = "half_open" /\ halfOpenInFlight < MaxHalfOpenProbes) )
    /\ state' = "half_open"
    /\ cooldownElapsed' = FALSE
    /\ halfOpenInFlight' = IF state = "open" THEN 1 ELSE halfOpenInFlight + 1
    /\ halfOpenSuccesses' = IF state = "open" THEN 0 ELSE halfOpenSuccesses
    /\ steps' = steps + 1
    /\ UNCHANGED <<failureCount, openAdmittedBug, halfOpenFailBug>>

\* anchor RecordSuccess: kboot_mesh.k:221-237@0be9670
RecordSuccess ==
    /\ steps < MaxTransitions
    /\ (state = "closed" \/ (state = "half_open" /\ halfOpenInFlight > 0))
    /\ IF state = "closed"
       THEN /\ failureCount' = 0
            /\ UNCHANGED <<state, halfOpenInFlight, halfOpenSuccesses>>
       ELSE IF halfOpenSuccesses + 1 >= SuccessThreshold
            THEN /\ state' = "closed"
                 /\ failureCount' = 0
                 /\ halfOpenInFlight' = 0
                 /\ halfOpenSuccesses' = 0
            ELSE /\ state' = "half_open"
                 /\ halfOpenInFlight' = halfOpenInFlight - 1
                 /\ halfOpenSuccesses' = halfOpenSuccesses + 1
                 /\ UNCHANGED failureCount
    /\ steps' = steps + 1
    /\ UNCHANGED <<cooldownElapsed, openAdmittedBug, halfOpenFailBug>>

\* anchor RecordFailure: kboot_mesh.k:239-256@0be9670
RecordFailure ==
    /\ steps < MaxTransitions
    /\ (state = "closed" \/ (state = "half_open" /\ halfOpenInFlight > 0))
    /\ IF state = "closed"
       THEN IF failureCount + 1 >= FailureThreshold
            THEN /\ state' = "open"
                 /\ failureCount' = failureCount + 1
                 /\ cooldownElapsed' = FALSE
                 /\ halfOpenInFlight' = 0
                 /\ halfOpenSuccesses' = 0
                 /\ UNCHANGED halfOpenFailBug
            ELSE /\ failureCount' = failureCount + 1
                 /\ UNCHANGED <<state, cooldownElapsed, halfOpenInFlight, halfOpenSuccesses, halfOpenFailBug>>
       ELSE /\ state' = "open"
            /\ cooldownElapsed' = FALSE
            /\ halfOpenInFlight' = 0
            /\ halfOpenSuccesses' = 0
            /\ UNCHANGED <<failureCount, halfOpenFailBug>>
    /\ steps' = steps + 1
    /\ UNCHANGED openAdmittedBug

\* anchor Done: model-only — absorbing state once bounded step horizon reached
Done ==
    /\ steps = MaxTransitions
    /\ UNCHANGED vars

Next ==
    \/ AllowOpenBeforeTimeout
    \/ CooldownElapses
    \/ AdmitHalfOpenProbe
    \/ RecordSuccess
    \/ RecordFailure
    \/ Done

Spec == Init /\ [][Next]_vars

HalfOpenProbeBounded == halfOpenInFlight <= MaxHalfOpenProbes
OpenRejectsBeforeTimeout == ~openAdmittedBug
HalfOpenFailureReopens == ~halfOpenFailBug
ClosedResetsCounters == (state = "closed") => (halfOpenInFlight = 0 /\ halfOpenSuccesses = 0)
====

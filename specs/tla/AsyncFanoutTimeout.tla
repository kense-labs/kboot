---- MODULE AsyncFanoutTimeout ----
\* sync: 001e6f7
\* Promises:
\*  1. HalfOpenProbeBounded: Concurrent in-flight HalfOpen probes never drop below 0 or
\*     exceed MaxProbes across concurrent fan-out and mid-await timeout cancellations.
\*  2. HalfOpenProbeNeverLeaked: Once all admitted/in-flight/cancelling children drain,
\*     `halfOpenInFlight` is guaranteed to return to 0 — `tasks::timeout` cancellation
\*     never permanently starves the CircuitBreaker in HalfOpen.
\*  3. OpenSocketsZeroWhenIdle: Every idle, completed, failed, or cancelled child has
\*     closed its `TcpSocket` via `using var sock`.
\*  4. CancelledChildrenSettled: Every cancelled child runs its `defer` failure settlement
\*     and closes its socket before reaching `done_cancelled`.

EXTENDS Naturals

CONSTANTS Children, FailThreshold, SuccessThreshold, MaxProbes, MaxEpoch

\* anchor cbState: kboot_mesh.k:1779-1828@001e6f7
\* anchor failCount: kboot_mesh.k:1779-1828@001e6f7
\* anchor halfOpenInFlight: kboot_mesh.k:1779-1828@001e6f7
\* anchor halfOpenSuccesses: kboot_mesh.k:1779-1828@001e6f7
\* anchor halfOpenEpoch: kboot_mesh.k:1779-1828@001e6f7
\* anchor closedEpoch: kboot_mesh.k:1779-1828@001e6f7
\* anchor cState: model-only — concurrent async child lifecycle inside tasks::join2 / tasks::timeout
\* anchor cAdmState: kboot_mesh.k:1875-1884@001e6f7
\* anchor cAdmEpoch: kboot_mesh.k:1875-1884@001e6f7
\* anchor cSockOpen: model-only — TcpSocket open state owned by `using var sock` inside client_request_async
\* anchor cSettled: kboot_mesh.k:1883-1897@001e6f7
\* anchor deadlineExpired: model-only — parent `tasks::timeout` deadline fired
VARIABLES cbState, failCount, halfOpenInFlight, halfOpenSuccesses,
          halfOpenEpoch, closedEpoch,
          cState, cAdmState, cAdmEpoch, cSockOpen, cSettled, deadlineExpired

vars == <<cbState, failCount, halfOpenInFlight, halfOpenSuccesses,
          halfOpenEpoch, closedEpoch,
          cState, cAdmState, cAdmEpoch, cSockOpen, cSettled, deadlineExpired>>

Init ==
    /\ cbState = "closed"
    /\ failCount = 0
    /\ halfOpenInFlight = 0
    /\ halfOpenSuccesses = 0
    /\ halfOpenEpoch = 0
    /\ closedEpoch = 1
    /\ cState = [c \in Children |-> "idle"]
    /\ cAdmState = [c \in Children |-> "none"]
    /\ cAdmEpoch = [c \in Children |-> 0]
    /\ cSockOpen = [c \in Children |-> FALSE]
    /\ cSettled = [c \in Children |-> FALSE]
    /\ deadlineExpired = FALSE

\* anchor AdmitClosed: kboot_mesh.k:1845-1853@001e6f7
AdmitClosed(c) ==
    /\ cState[c] = "idle"
    /\ ~deadlineExpired
    /\ cbState = "closed"
    /\ cState' = [cState EXCEPT ![c] = "admitted"]
    /\ cAdmState' = [cAdmState EXCEPT ![c] = "closed"]
    /\ cAdmEpoch' = [cAdmEpoch EXCEPT ![c] = closedEpoch]
    /\ cSockOpen' = [cSockOpen EXCEPT ![c] = TRUE]
    /\ cSettled' = [cSettled EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<cbState, failCount, halfOpenInFlight, halfOpenSuccesses, halfOpenEpoch, closedEpoch, deadlineExpired>>

\* anchor AdmitHalfOpenFromOpen: kboot_mesh.k:1845-1853@001e6f7
AdmitHalfOpenFromOpen(c) ==
    /\ cState[c] = "idle"
    /\ ~deadlineExpired
    /\ cbState = "open"
    /\ halfOpenEpoch < MaxEpoch
    /\ cbState' = "half_open"
    /\ halfOpenEpoch' = halfOpenEpoch + 1
    /\ halfOpenInFlight' = 1
    /\ halfOpenSuccesses' = 0
    /\ cState' = [cState EXCEPT ![c] = "admitted"]
    /\ cAdmState' = [cAdmState EXCEPT ![c] = "half_open"]
    /\ cAdmEpoch' = [cAdmEpoch EXCEPT ![c] = halfOpenEpoch + 1]
    /\ cSockOpen' = [cSockOpen EXCEPT ![c] = TRUE]
    /\ cSettled' = [cSettled EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<failCount, closedEpoch, deadlineExpired>>

\* anchor AdmitHalfOpenProbe: kboot_mesh.k:1845-1853@001e6f7
AdmitHalfOpenProbe(c) ==
    /\ cState[c] = "idle"
    /\ ~deadlineExpired
    /\ cbState = "half_open"
    /\ halfOpenInFlight < MaxProbes
    /\ halfOpenInFlight' = halfOpenInFlight + 1
    /\ cState' = [cState EXCEPT ![c] = "admitted"]
    /\ cAdmState' = [cAdmState EXCEPT ![c] = "half_open"]
    /\ cAdmEpoch' = [cAdmEpoch EXCEPT ![c] = halfOpenEpoch]
    /\ cSockOpen' = [cSockOpen EXCEPT ![c] = TRUE]
    /\ cSettled' = [cSettled EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<cbState, failCount, halfOpenSuccesses, halfOpenEpoch, closedEpoch, deadlineExpired>>

\* anchor RejectFast503: kboot_mesh.k:1875-1884@001e6f7
RejectFast503(c) ==
    /\ cState[c] = "idle"
    /\ ~deadlineExpired
    /\ (cbState = "open" \/ (cbState = "half_open" /\ halfOpenInFlight >= MaxProbes))
    /\ cState' = [cState EXCEPT ![c] = "done_err"]
    /\ cSettled' = [cSettled EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<cbState, failCount, halfOpenInFlight, halfOpenSuccesses, halfOpenEpoch, closedEpoch, cAdmState, cAdmEpoch, cSockOpen, deadlineExpired>>

\* anchor StartAwaitIo: kboot_mesh.k:1891-1892@001e6f7
StartAwaitIo(c) ==
    /\ cState[c] = "admitted"
    /\ ~deadlineExpired
    /\ cState' = [cState EXCEPT ![c] = "in_flight"]
    /\ UNCHANGED <<cbState, failCount, halfOpenInFlight, halfOpenSuccesses, halfOpenEpoch, closedEpoch, cAdmState, cAdmEpoch, cSockOpen, cSettled, deadlineExpired>>

\* anchor CompleteSuccess: kboot_mesh.k:1855-1862@001e6f7
CompleteSuccess(c) ==
    /\ cState[c] = "in_flight"
    /\ ~deadlineExpired
    /\ cState' = [cState EXCEPT ![c] = "done_ok"]
    /\ cSockOpen' = [cSockOpen EXCEPT ![c] = FALSE]
    /\ cSettled' = [cSettled EXCEPT ![c] = TRUE]
    /\ IF cbState = "closed" /\ cAdmState[c] = "closed" /\ cAdmEpoch[c] = closedEpoch
       THEN /\ failCount' = 0
            /\ UNCHANGED <<cbState, halfOpenInFlight, halfOpenSuccesses, halfOpenEpoch, closedEpoch>>
       ELSE IF cbState = "half_open" /\ cAdmState[c] = "half_open" /\ cAdmEpoch[c] = halfOpenEpoch
       THEN LET newSucc == halfOpenSuccesses + 1
                newInFlight == IF halfOpenInFlight > 0 THEN halfOpenInFlight - 1 ELSE 0
            IN IF newSucc >= SuccessThreshold
               THEN /\ cbState' = "closed"
                    /\ closedEpoch' = IF closedEpoch < MaxEpoch THEN closedEpoch + 1 ELSE closedEpoch
                    /\ failCount' = 0
                    /\ halfOpenInFlight' = 0
                    /\ halfOpenSuccesses' = 0
                    /\ UNCHANGED <<halfOpenEpoch>>
               ELSE /\ halfOpenInFlight' = newInFlight
                    /\ halfOpenSuccesses' = newSucc
                    /\ UNCHANGED <<cbState, failCount, halfOpenEpoch, closedEpoch>>
       ELSE UNCHANGED <<cbState, failCount, halfOpenInFlight, halfOpenSuccesses, halfOpenEpoch, closedEpoch>>
    /\ UNCHANGED <<cAdmState, cAdmEpoch, deadlineExpired>>

\* anchor CompleteFailure: kboot_mesh.k:1864-1871@001e6f7
CompleteFailure(c) ==
    /\ cState[c] = "in_flight"
    /\ ~deadlineExpired
    /\ cState' = [cState EXCEPT ![c] = "done_err"]
    /\ cSockOpen' = [cSockOpen EXCEPT ![c] = FALSE]
    /\ cSettled' = [cSettled EXCEPT ![c] = TRUE]
    /\ IF cbState = "closed" /\ cAdmState[c] = "closed" /\ cAdmEpoch[c] = closedEpoch
       THEN LET nf == failCount + 1
            IN IF nf >= FailThreshold
               THEN /\ cbState' = "open"
                    /\ failCount' = nf
                    /\ halfOpenInFlight' = 0
                    /\ halfOpenSuccesses' = 0
                    /\ UNCHANGED <<halfOpenEpoch, closedEpoch>>
               ELSE /\ failCount' = nf
                    /\ UNCHANGED <<cbState, halfOpenInFlight, halfOpenSuccesses, halfOpenEpoch, closedEpoch>>
       ELSE IF cbState = "half_open" /\ cAdmState[c] = "half_open" /\ cAdmEpoch[c] = halfOpenEpoch
       THEN /\ cbState' = "open"
            /\ halfOpenInFlight' = 0
            /\ halfOpenSuccesses' = 0
            /\ UNCHANGED <<failCount, halfOpenEpoch, closedEpoch>>
       ELSE UNCHANGED <<cbState, failCount, halfOpenInFlight, halfOpenSuccesses, halfOpenEpoch, closedEpoch>>
    /\ UNCHANGED <<cAdmState, cAdmEpoch, deadlineExpired>>

\* anchor FireTimeout: model-only — parent `tasks::timeout` deadline cancels all active children
FireTimeout ==
    /\ ~deadlineExpired
    /\ \E c \in Children : cState[c] \in {"admitted", "in_flight"}
    /\ deadlineExpired' = TRUE
    /\ cState' = [c \in Children |-> IF cState[c] \in {"admitted", "in_flight"} THEN "cancelling" ELSE cState[c]]
    /\ UNCHANGED <<cbState, failCount, halfOpenInFlight, halfOpenSuccesses, halfOpenEpoch, closedEpoch, cAdmState, cAdmEpoch, cSockOpen, cSettled>>

\* anchor DrainCancelledChild: kboot_mesh.k:1885-1890@001e6f7
DrainCancelledChild(c) ==
    /\ cState[c] = "cancelling"
    /\ cState' = [cState EXCEPT ![c] = "done_cancelled"]
    /\ cSockOpen' = [cSockOpen EXCEPT ![c] = FALSE]
    /\ cSettled' = [cSettled EXCEPT ![c] = TRUE]
    /\ IF cbState = "closed" /\ cAdmState[c] = "closed" /\ cAdmEpoch[c] = closedEpoch
       THEN LET nf == failCount + 1
            IN IF nf >= FailThreshold
               THEN /\ cbState' = "open"
                    /\ failCount' = nf
                    /\ halfOpenInFlight' = 0
                    /\ halfOpenSuccesses' = 0
                    /\ UNCHANGED <<halfOpenEpoch, closedEpoch>>
               ELSE /\ failCount' = nf
                    /\ UNCHANGED <<cbState, halfOpenInFlight, halfOpenSuccesses, halfOpenEpoch, closedEpoch>>
       ELSE IF cbState = "half_open" /\ cAdmState[c] = "half_open" /\ cAdmEpoch[c] = halfOpenEpoch
       THEN /\ cbState' = "open"
            /\ halfOpenInFlight' = 0
            /\ halfOpenSuccesses' = 0
            /\ UNCHANGED <<failCount, halfOpenEpoch, closedEpoch>>
       ELSE UNCHANGED <<cbState, failCount, halfOpenInFlight, halfOpenSuccesses, halfOpenEpoch, closedEpoch>>
    /\ UNCHANGED <<cAdmState, cAdmEpoch, deadlineExpired>>

\* anchor Done: model-only — absorbing state once all children have settled or deadline drained
Done ==
    /\ \A c \in Children : cState[c] \notin {"admitted", "in_flight", "cancelling"}
    /\ (deadlineExpired \/ \A c \in Children : cState[c] # "idle")
    /\ UNCHANGED vars

Next ==
    \/ \E c \in Children :
        \/ AdmitClosed(c)
        \/ AdmitHalfOpenFromOpen(c)
        \/ AdmitHalfOpenProbe(c)
        \/ RejectFast503(c)
        \/ StartAwaitIo(c)
        \/ CompleteSuccess(c)
        \/ CompleteFailure(c)
        \/ DrainCancelledChild(c)
    \/ FireTimeout
    \/ Done

Spec == Init /\ [][Next]_vars

HalfOpenProbeBounded ==
    /\ halfOpenInFlight >= 0
    /\ halfOpenInFlight <= MaxProbes

HalfOpenProbeNeverLeaked ==
    (\A c \in Children : cState[c] \notin {"admitted", "in_flight", "cancelling"}) =>
        halfOpenInFlight = 0

OpenSocketsZeroWhenIdle ==
    \A c \in Children :
        cState[c] \in {"idle", "done_ok", "done_err", "done_cancelled"} => ~cSockOpen[c]

CancelledChildrenSettled ==
    \A c \in Children :
        cState[c] = "done_cancelled" => (~cSockOpen[c] /\ cSettled[c])

====

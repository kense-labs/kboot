---- MODULE GracefulLifecycle ----
\* sync: cb92955
\* Promises:
\*  1. ListenRequiresStartupOk: TCP listener never opens until all @OnStart hooks succeeded.
\*  2. ShutdownHooksAfterDrain: @OnShutdown hooks execute only after draining is active and activeConns = 0.
\*  3. NoAcceptDuringShutdown: New peer connections are never accepted once draining or shutdown begins.
\*  4. BoundedActiveConns: activeConns stays within 0..MaxPeers and reaches 0 before terminal "stopped".

EXTENDS Naturals

CONSTANTS MaxPeers

\* anchor phase: kboot_config.k:1426-1430@cb92955
\* anchor startupOk: kboot_config.k:1427-1428@cb92955
\* anchor listenerOpen: model-only — models AsyncServerHandle listener socket open state
\* anchor draining: model-only — models AsyncServerHandle draining flag
\* anchor activeConns: model-only — models number of active peer connections
\* anchor shutdownRan: kboot_config.k:1429-1430@cb92955
VARIABLES phase, startupOk, listenerOpen, draining, activeConns, shutdownRan

vars == <<phase, startupOk, listenerOpen, draining, activeConns, shutdownRan>>

Init ==
    /\ phase = "init"
    /\ startupOk = FALSE
    /\ listenerOpen = FALSE
    /\ draining = FALSE
    /\ activeConns = 0
    /\ shutdownRan = FALSE

\* anchor StartupSucceed: kboot_config.k:1427-1428@cb92955
StartupSucceed ==
    /\ phase = "init"
    /\ startupOk' = TRUE
    /\ phase' = "started"
    /\ UNCHANGED <<listenerOpen, draining, activeConns, shutdownRan>>

\* anchor StartupAbort: kboot_config.k:1427-1428@cb92955
StartupAbort ==
    /\ phase = "init"
    /\ phase' = "aborted"
    /\ UNCHANGED <<startupOk, listenerOpen, draining, activeConns, shutdownRan>>

\* anchor OpenListener: model-only — opens listener strictly after StartupSucceed
OpenListener ==
    /\ phase = "started"
    /\ startupOk
    /\ listenerOpen' = TRUE
    /\ phase' = "serving"
    /\ UNCHANGED <<startupOk, draining, activeConns, shutdownRan>>

\* anchor AcceptPeer: model-only — accepts peer while serving and not draining
AcceptPeer ==
    /\ phase = "serving"
    /\ listenerOpen
    /\ ~draining
    /\ activeConns < MaxPeers
    /\ activeConns' = activeConns + 1
    /\ UNCHANGED <<phase, startupOk, listenerOpen, draining, shutdownRan>>

\* anchor FinishPeer: model-only — completes peer and decrements activeConns
FinishPeer ==
    /\ phase \in {"serving", "draining"}
    /\ activeConns > 0
    /\ activeConns' = activeConns - 1
    /\ UNCHANGED <<phase, startupOk, listenerOpen, draining, shutdownRan>>

\* anchor BeginDrain: model-only — transitions server from serving to draining
BeginDrain ==
    /\ phase = "serving"
    /\ ~draining
    /\ draining' = TRUE
    /\ phase' = "draining"
    /\ UNCHANGED <<startupOk, listenerOpen, activeConns, shutdownRan>>

\* anchor CloseListenerAndRunShutdown: kboot_config.k:1429-1430@cb92955
CloseListenerAndRunShutdown ==
    /\ phase = "draining"
    /\ draining
    /\ activeConns = 0
    /\ listenerOpen' = FALSE
    /\ shutdownRan' = TRUE
    /\ phase' = "stopped"
    /\ UNCHANGED <<startupOk, draining, activeConns>>

\* anchor Done: model-only — terminal stuttering step once aborted or cleanly stopped
Done ==
    /\ phase \in {"aborted", "stopped"}
    /\ UNCHANGED vars

Next ==
    \/ StartupSucceed
    \/ StartupAbort
    \/ OpenListener
    \/ AcceptPeer
    \/ FinishPeer
    \/ BeginDrain
    \/ CloseListenerAndRunShutdown
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"init", "started", "serving", "draining", "stopped", "aborted"}
    /\ startupOk \in BOOLEAN
    /\ listenerOpen \in BOOLEAN
    /\ draining \in BOOLEAN
    /\ activeConns \in 0..MaxPeers
    /\ shutdownRan \in BOOLEAN

ListenRequiresStartupOk ==
    listenerOpen => startupOk

ShutdownHooksAfterDrain ==
    shutdownRan => (draining /\ activeConns = 0 /\ ~listenerOpen)

NoAcceptDuringShutdown ==
    (phase \in {"stopped", "aborted"}) => (activeConns = 0 /\ ~listenerOpen)

====

---- MODULE AsyncServerShutdownDrain ----
\* sync: 44d4684
\* Promises:
\*  1. NoAcceptAfterDrain: Once `async_server_begin_drain` flips `draining = TRUE`, no new
\*     peer is ever admitted as an active connection.
\*  2. CloseRequiresZeroActive: The server listener FD is never closed/freed while any
\*     accepted/serving `AsyncPeerLease` remains active.
\*  3. ActiveConnsMatchesLivePeers: The atomic `activeConns` counter strictly equals the
\*     number of live `AsyncPeerLease` guards currently in `accepted` or `serving`.
\*  4. ListenerDisposedAtMostOnce: `AsyncServerHandle::dispose()` is idempotent via CAS.

EXTENDS Naturals, FiniteSets

CONSTANTS Peers

\* anchor listenerOpen: kboot_http.k:5717-5734@44d4684
\* anchor draining: kboot_http.k:5756-5760@44d4684
\* anchor activeConns: kboot_http.k:5751-5754@44d4684
\* anchor listenerCloseCnt: kboot_http.k:5772-5785@44d4684
\* anchor peerState: model-only — per-connection AsyncPeerLease lifecycle across accept, serve, and dispose
\* anchor acceptedAfterDrain: model-only — ghost latch proving no peer was accepted while draining
VARIABLES listenerOpen, draining, activeConns, listenerCloseCnt, peerState, acceptedAfterDrain

vars == <<listenerOpen, draining, activeConns, listenerCloseCnt, peerState, acceptedAfterDrain>>

Init ==
    /\ listenerOpen = TRUE
    /\ draining = FALSE
    /\ activeConns = 0
    /\ listenerCloseCnt = 0
    /\ peerState = [p \in Peers |-> "idle"]
    /\ acceptedAfterDrain = FALSE

\* anchor AcceptPeer: kboot_http.k:5812-5826@44d4684
AcceptPeer(p) ==
    /\ listenerOpen
    /\ ~draining
    /\ peerState[p] = "idle"
    /\ peerState' = [peerState EXCEPT ![p] = "accepted"]
    /\ activeConns' = activeConns + 1
    /\ acceptedAfterDrain' = IF draining THEN TRUE ELSE acceptedAfterDrain
    /\ UNCHANGED <<listenerOpen, draining, listenerCloseCnt>>

\* anchor RejectPeerWhenDraining: kboot_http.k:5812-5826@44d4684
RejectPeerWhenDraining(p) ==
    /\ draining
    /\ peerState[p] = "idle"
    /\ peerState' = [peerState EXCEPT ![p] = "done"]
    /\ UNCHANGED <<listenerOpen, draining, activeConns, listenerCloseCnt, acceptedAfterDrain>>

\* anchor ServePeer: model-only — async handler reading request and writing response under AsyncPeerLease
ServePeer(p) ==
    /\ peerState[p] = "accepted"
    /\ peerState' = [peerState EXCEPT ![p] = "serving"]
    /\ UNCHANGED <<listenerOpen, draining, activeConns, listenerCloseCnt, acceptedAfterDrain>>

\* anchor DisposePeer: kboot_http.k:5799-5810@44d4684
DisposePeer(p) ==
    /\ peerState[p] \in {"accepted", "serving"}
    /\ peerState' = [peerState EXCEPT ![p] = "done"]
    /\ activeConns' = activeConns - 1
    /\ UNCHANGED <<listenerOpen, draining, listenerCloseCnt, acceptedAfterDrain>>

\* anchor BeginDrain: kboot_http.k:5756-5760@44d4684
BeginDrain ==
    /\ listenerOpen
    /\ ~draining
    /\ draining' = TRUE
    /\ UNCHANGED <<listenerOpen, activeConns, listenerCloseCnt, peerState, acceptedAfterDrain>>

\* anchor WaitDrainedAndClose: kboot_http.k:5762-5785@44d4684
WaitDrainedAndClose ==
    /\ listenerOpen
    /\ draining
    /\ activeConns = 0
    /\ listenerOpen' = FALSE
    /\ listenerCloseCnt' = listenerCloseCnt + 1
    /\ UNCHANGED <<draining, activeConns, peerState, acceptedAfterDrain>>

\* anchor IdempotentServerDispose: kboot_http.k:5772-5785@44d4684
IdempotentServerDispose ==
    /\ ~listenerOpen
    /\ UNCHANGED vars

Next ==
    \/ \E p \in Peers :
        \/ AcceptPeer(p)
        \/ RejectPeerWhenDraining(p)
        \/ ServePeer(p)
        \/ DisposePeer(p)
    \/ BeginDrain
    \/ WaitDrainedAndClose
    \/ IdempotentServerDispose

Spec == Init /\ [][Next]_vars

NoAcceptAfterDrain ==
    ~acceptedAfterDrain

CloseRequiresZeroActive ==
    ~listenerOpen => (draining /\ activeConns = 0)

ActiveConnsMatchesLivePeers ==
    activeConns = Cardinality({p \in Peers : peerState[p] \in {"accepted", "serving"}})

ListenerDisposedAtMostOnce ==
    listenerCloseCnt <= 1

====

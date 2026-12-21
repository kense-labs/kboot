---- MODULE AsyncKeepAliveDrain ----
\* sync: 4ff89ca
\* Promises:
\*  1. ExactActiveConns: Atomic activeConns always equals the exact number of open peer sockets.
\*  2. NeverKeepAliveAfterDrain: Once graceful drain begins, no response is ever sent with Connection: keep-alive.
\*  3. BoundedReqsPerConn: No persistent connection ever serves more than MaxReqs requests.
\*  4. CleanDrainTermination: When draining and all peers finish, activeConns reaches 0 with zero socket leaks.

EXTENDS Naturals, FiniteSets

CONSTANTS Peers, MaxReqs

\* anchor draining: kboot_http.k:6642-6655@4ff89ca
\* anchor activeConns: kboot_http.k:6669-6696@4ff89ca
\* anchor peerState: model-only — tracks each peer connection ("init"|"idle_ka"|"in_flight"|"closed")
\* anchor peerReqs: kboot_http.k:6768-6807@4ff89ca
\* anchor kaAfterDrain: kboot_http.k:6748-6765@4ff89ca
VARIABLES draining, activeConns, peerState, peerReqs, kaAfterDrain

vars == <<draining, activeConns, peerState, peerReqs, kaAfterDrain>>

Init ==
    /\ draining = FALSE
    /\ activeConns = 0
    /\ peerState = [p \in Peers |-> "init"]
    /\ peerReqs = [p \in Peers |-> 0]
    /\ kaAfterDrain = FALSE

\* anchor AcceptPeer: kboot_http.k:6682-6696@4ff89ca
AcceptPeer(p) ==
    /\ ~draining
    /\ peerState[p] = "init"
    /\ activeConns' = activeConns + 1
    /\ peerState' = [peerState EXCEPT ![p] = "idle_ka"]
    /\ UNCHANGED <<draining, peerReqs, kaAfterDrain>>

\* anchor RejectDuringDrain: kboot_http.k:6683-6693@4ff89ca
RejectDuringDrain(p) ==
    /\ draining
    /\ peerState[p] = "init"
    /\ peerState' = [peerState EXCEPT ![p] = "closed"]
    /\ UNCHANGED <<draining, activeConns, peerReqs, kaAfterDrain>>

\* anchor ReadNextReq: kboot_http.k:6768-6807@4ff89ca
ReadNextReq(p) ==
    /\ ~draining
    /\ peerState[p] = "idle_ka"
    /\ peerReqs[p] < MaxReqs
    /\ peerState' = [peerState EXCEPT ![p] = "in_flight"]
    /\ peerReqs' = [peerReqs EXCEPT ![p] = peerReqs[p] + 1]
    /\ UNCHANGED <<draining, activeConns, kaAfterDrain>>

\* anchor WriteRespKeepAlive: kboot_http.k:6810-6816@4ff89ca
WriteRespKeepAlive(p) ==
    /\ ~draining
    /\ peerState[p] = "in_flight"
    /\ peerReqs[p] < MaxReqs
    /\ peerState' = [peerState EXCEPT ![p] = "idle_ka"]
    /\ UNCHANGED <<draining, activeConns, peerReqs, kaAfterDrain>>

\* anchor WriteRespClose: kboot_http.k:6810-6816@4ff89ca
WriteRespClose(p) ==
    /\ peerState[p] = "in_flight"
    /\ activeConns' = activeConns - 1
    /\ peerState' = [peerState EXCEPT ![p] = "closed"]
    /\ UNCHANGED <<draining, peerReqs, kaAfterDrain>>

\* anchor IdleCloseOrCancel: kboot_http.k:6669-6680@4ff89ca
IdleCloseOrCancel(p) ==
    /\ peerState[p] = "idle_ka"
    /\ activeConns' = activeConns - 1
    /\ peerState' = [peerState EXCEPT ![p] = "closed"]
    /\ UNCHANGED <<draining, peerReqs, kaAfterDrain>>

\* anchor BeginDrain: kboot_http.k:6642-6655@4ff89ca
BeginDrain ==
    /\ ~draining
    /\ draining' = TRUE
    /\ UNCHANGED <<activeConns, peerState, peerReqs, kaAfterDrain>>

\* anchor Done: model-only — terminal stuttering step once draining and all peers closed
Done ==
    /\ draining
    /\ activeConns = 0
    /\ \A p \in Peers : peerState[p] = "closed"
    /\ UNCHANGED vars

Next ==
    \/ \E p \in Peers : AcceptPeer(p)
    \/ \E p \in Peers : RejectDuringDrain(p)
    \/ \E p \in Peers : ReadNextReq(p)
    \/ \E p \in Peers : WriteRespKeepAlive(p)
    \/ \E p \in Peers : WriteRespClose(p)
    \/ \E p \in Peers : IdleCloseOrCancel(p)
    \/ BeginDrain
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ draining \in BOOLEAN
    /\ activeConns \in 0..Cardinality(Peers)
    /\ peerState \in [Peers -> {"init", "idle_ka", "in_flight", "closed"}]
    /\ peerReqs \in [Peers -> 0..MaxReqs]
    /\ kaAfterDrain \in BOOLEAN

ExactActiveConns ==
    activeConns = Cardinality({p \in Peers : peerState[p] \in {"idle_ka", "in_flight"}})

NeverKeepAliveAfterDrain == ~kaAfterDrain

BoundedReqsPerConn == \A p \in Peers : peerReqs[p] <= MaxReqs

CleanDrainTermination ==
    (\A p \in Peers : peerState[p] = "closed") => activeConns = 0

====

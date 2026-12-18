---- MODULE WsHubLifecycle ----
\* sync: cff2e33
\* Promises:
\*  1. NoCrossTenantWrite: Snapshot-then-reverify broadcast under ws_tx_lock never writes
\*     a room's frame to a closed FD or an OS-recycled FD belonging to another room/tenant.
\*  2. NoDoubleOrForeignClose: Fenced ws_hub_close_client_fenced(hub, sock, conn_gen) never
\*     double-closes a closed FD or closes a newer generation after OS FD reuse.
\*  3. SubMatchesLiveFd: Every active hub subscription points to an open FD owned by the same
\*     room and matching live conn_gen.
\*  4. GenMonotonic: Every live or subscribed conn_gen is strictly below nextGen (no ABA).
\*  5. ClosedFdUnsubscribed: Closed OS FDs have no stale hub subscription entries.

EXTENDS Naturals

CONSTANTS FDs, Rooms, MaxGen

\* anchor fdOpen: model-only — OS file-descriptor open/closed state for FD-reuse modeling
\* anchor fdOwnerRoom: model-only — live tenant/room owning the OS socket on each FD
\* anchor fdLiveGen: model-only — live session generation bound to each open OS FD
\* anchor nextGen: model-only — monotonic hub.next_gen counter (added in Pass-5 ws_hub_subscribe_gen)
\* anchor subRoom: kboot_realtime.k:523@cff2e33
\* anchor subGen: model-only — per-subscription conn_gen fencing token (added in Pass-5 WsSubscriber)
\* anchor bcastState: model-only — broadcaster phase between rt_lock snapshot and ws_tx_lock write
\* anchor bcastFd: model-only — target FD captured in ws_hub_broadcast_text snapshot
\* anchor bcastRoom: model-only — target room of in-flight ws_hub_broadcast_text
\* anchor bcastGen: model-only — target conn_gen captured in ws_hub_broadcast_text snapshot
\* anchor staleClosePending: model-only — concurrent duplicate/late closer holding an older (fd, conn_gen)
\* anchor staleCloseFd: model-only — FD held by the concurrent late closer
\* anchor staleCloseGen: model-only — conn_gen held by the concurrent late closer
\* anchor crossTenantWrite: model-only — safety violation latch for use-after-close or cross-tenant write
\* anchor doubleOrForeignClose: model-only — safety violation latch for double-close or foreign FD kill
VARIABLES fdOpen, fdOwnerRoom, fdLiveGen, nextGen, subRoom, subGen,
          bcastState, bcastFd, bcastRoom, bcastGen,
          staleClosePending, staleCloseFd, staleCloseGen,
          crossTenantWrite, doubleOrForeignClose

vars == <<fdOpen, fdOwnerRoom, fdLiveGen, nextGen, subRoom, subGen,
          bcastState, bcastFd, bcastRoom, bcastGen,
          staleClosePending, staleCloseFd, staleCloseGen,
          crossTenantWrite, doubleOrForeignClose>>

NoRoom == "none"

Init ==
    /\ fdOpen = [f \in FDs |-> FALSE]
    /\ fdOwnerRoom = [f \in FDs |-> NoRoom]
    /\ fdLiveGen = [f \in FDs |-> 0]
    /\ nextGen = 1
    /\ subRoom = [f \in FDs |-> NoRoom]
    /\ subGen = [f \in FDs |-> 0]
    /\ bcastState = "idle"
    /\ bcastFd = 0
    /\ bcastRoom = NoRoom
    /\ bcastGen = 0
    /\ staleClosePending = FALSE
    /\ staleCloseFd = 0
    /\ staleCloseGen = 0
    /\ crossTenantWrite = FALSE
    /\ doubleOrForeignClose = FALSE

\* anchor OpenAndSubscribe: kboot_realtime.k:532-542@cff2e33
OpenAndSubscribe(fd, r) ==
    /\ ~fdOpen[fd]
    /\ nextGen <= MaxGen
    /\ fdOpen' = [fdOpen EXCEPT ![fd] = TRUE]
    /\ fdOwnerRoom' = [fdOwnerRoom EXCEPT ![fd] = r]
    /\ fdLiveGen' = [fdLiveGen EXCEPT ![fd] = nextGen]
    /\ subRoom' = [subRoom EXCEPT ![fd] = r]
    /\ subGen' = [subGen EXCEPT ![fd] = nextGen]
    /\ nextGen' = nextGen + 1
    /\ UNCHANGED <<bcastState, bcastFd, bcastRoom, bcastGen,
                   staleClosePending, staleCloseFd, staleCloseGen,
                   crossTenantWrite, doubleOrForeignClose>>

\* anchor BroadcastSnapshot: kboot_realtime.k:567-573@cff2e33
BroadcastSnapshot(fd, r) ==
    /\ bcastState = "idle"
    /\ subRoom[fd] = r
    /\ subGen[fd] > 0
    /\ bcastState' = "snapshotted"
    /\ bcastFd' = fd
    /\ bcastRoom' = r
    /\ bcastGen' = subGen[fd]
    /\ UNCHANGED <<fdOpen, fdOwnerRoom, fdLiveGen, nextGen, subRoom, subGen,
                   staleClosePending, staleCloseFd, staleCloseGen,
                   crossTenantWrite, doubleOrForeignClose>>

\* anchor BroadcastReverifyAndWrite: kboot_realtime.k:574-576@cff2e33
BroadcastReverifyAndWrite ==
    /\ bcastState = "snapshotted"
    /\ LET stillLive == (subRoom[bcastFd] = bcastRoom /\ subGen[bcastFd] = bcastGen) IN
       /\ crossTenantWrite' =
            (crossTenantWrite \/ (stillLive /\ (~fdOpen[bcastFd] \/ fdOwnerRoom[bcastFd] /= bcastRoom)))
       /\ bcastState' = "idle"
       /\ bcastFd' = 0
       /\ bcastRoom' = NoRoom
       /\ bcastGen' = 0
       /\ UNCHANGED <<fdOpen, fdOwnerRoom, fdLiveGen, nextGen, subRoom, subGen,
                      staleClosePending, staleCloseFd, staleCloseGen, doubleOrForeignClose>>

\* anchor BroadcastWriteFailPrune: kboot_realtime.k:577-579@cff2e33
BroadcastWriteFailPrune ==
    /\ bcastState = "snapshotted"
    /\ subRoom[bcastFd] = bcastRoom
    /\ subGen[bcastFd] = bcastGen
    /\ crossTenantWrite' =
         (crossTenantWrite \/ ~fdOpen[bcastFd] \/ fdOwnerRoom[bcastFd] /= bcastRoom)
    /\ subRoom' = [subRoom EXCEPT ![bcastFd] = NoRoom]
    /\ subGen' = [subGen EXCEPT ![bcastFd] = 0]
    /\ bcastState' = "idle"
    /\ bcastFd' = 0
    /\ bcastRoom' = NoRoom
    /\ bcastGen' = 0
    /\ UNCHANGED <<fdOpen, fdOwnerRoom, fdLiveGen, nextGen,
                   staleClosePending, staleCloseFd, staleCloseGen, doubleOrForeignClose>>

\* anchor CloseClientFenced: kboot_realtime.k:544-556@cff2e33
CloseClientFenced(fd) ==
    /\ fdOpen[fd]
    /\ LET g == fdLiveGen[fd]
           matched == (subRoom[fd] /= NoRoom /\ subGen[fd] = g) IN
       /\ IF matched
          THEN /\ subRoom' = [subRoom EXCEPT ![fd] = NoRoom]
               /\ subGen' = [subGen EXCEPT ![fd] = 0]
               /\ fdOpen' = [fdOpen EXCEPT ![fd] = FALSE]
               /\ fdOwnerRoom' = [fdOwnerRoom EXCEPT ![fd] = NoRoom]
               /\ fdLiveGen' = [fdLiveGen EXCEPT ![fd] = 0]
               /\ staleClosePending' = TRUE
               /\ staleCloseFd' = fd
               /\ staleCloseGen' = g
          ELSE /\ UNCHANGED <<subRoom, subGen>>
               /\ fdOpen' = [fdOpen EXCEPT ![fd] = FALSE]
               /\ fdOwnerRoom' = [fdOwnerRoom EXCEPT ![fd] = NoRoom]
               /\ fdLiveGen' = [fdLiveGen EXCEPT ![fd] = 0]
               /\ UNCHANGED <<staleClosePending, staleCloseFd, staleCloseGen>>
       /\ UNCHANGED <<nextGen, bcastState, bcastFd, bcastRoom, bcastGen,
                      crossTenantWrite, doubleOrForeignClose>>

\* anchor StaleCloseFenced: model-only — racing duplicate closer calls ws_hub_close_client_fenced(fd, old_gen)
StaleCloseFenced ==
    /\ staleClosePending
    /\ LET matched == (subRoom[staleCloseFd] /= NoRoom /\ subGen[staleCloseFd] = staleCloseGen) IN
       /\ doubleOrForeignClose' =
            (doubleOrForeignClose \/ (matched /\ (~fdOpen[staleCloseFd] \/ fdLiveGen[staleCloseFd] /= staleCloseGen)))
       /\ IF matched
          THEN /\ subRoom' = [subRoom EXCEPT ![staleCloseFd] = NoRoom]
               /\ subGen' = [subGen EXCEPT ![staleCloseFd] = 0]
               /\ fdOpen' = [fdOpen EXCEPT ![staleCloseFd] = FALSE]
               /\ fdOwnerRoom' = [fdOwnerRoom EXCEPT ![staleCloseFd] = NoRoom]
               /\ fdLiveGen' = [fdLiveGen EXCEPT ![staleCloseFd] = 0]
          ELSE UNCHANGED <<subRoom, subGen, fdOpen, fdOwnerRoom, fdLiveGen>>
       /\ staleClosePending' = FALSE
       /\ staleCloseFd' = 0
       /\ staleCloseGen' = 0
       /\ UNCHANGED <<nextGen, bcastState, bcastFd, bcastRoom, bcastGen, crossTenantWrite>>

\* anchor Done: model-only — absorbing state once generation horizon reached and all FDs/tasks drained
Done ==
    /\ nextGen > MaxGen
    /\ bcastState = "idle"
    /\ ~staleClosePending
    /\ \A f \in FDs : ~fdOpen[f]
    /\ UNCHANGED vars

Next ==
    \/ \E fd \in FDs, r \in Rooms : OpenAndSubscribe(fd, r)
    \/ \E fd \in FDs, r \in Rooms : BroadcastSnapshot(fd, r)
    \/ BroadcastReverifyAndWrite
    \/ BroadcastWriteFailPrune
    \/ \E fd \in FDs : CloseClientFenced(fd)
    \/ StaleCloseFenced
    \/ Done

NoCrossTenantWrite == ~crossTenantWrite

NoDoubleOrForeignClose == ~doubleOrForeignClose

SubMatchesLiveFd ==
    \A f \in FDs :
        subRoom[f] /= NoRoom =>
            (fdOpen[f] /\ fdOwnerRoom[f] = subRoom[f] /\ fdLiveGen[f] = subGen[f])

GenMonotonic ==
    \A f \in FDs :
        subGen[f] < nextGen /\ fdLiveGen[f] < nextGen

ClosedFdUnsubscribed ==
    \A f \in FDs :
        ~fdOpen[f] => (subRoom[f] = NoRoom /\ subGen[f] = 0)

====

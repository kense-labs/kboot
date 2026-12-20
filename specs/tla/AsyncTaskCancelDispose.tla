---- MODULE AsyncTaskCancelDispose ----
\* sync: ce7b95d
\* Promises:
\*  1. ZeroResourceLeakOnTerminal: Once any async task finishes normally or via cancellation,
\*     its outer TcpSocket is closed and no inner transaction remains active.
\*  2. DisposeAtMostOnce: Idempotent `dispose()` guards ensure neither the outer TcpSocket
\*     nor the inner TxGuard is disposed more than once.
\*  3. CancelRollsBackUncommittedTx: A cancelled async task never leaves an inner transaction
\*     committed; any active transaction is deterministically rolled back during unwind.
\*  4. LifoDisposalOrder: Outer TcpSocket is never disposed while an inner `using` TxGuard
\*     is still active (strict LIFO unwinding order across normal exit, error, and cancel).

EXTENDS Naturals

CONSTANTS Tasks

\* anchor taskState: model-only — async task lifecycle across nested `using` scopes and await suspension
\* anchor sockOpen: kboot_http.k:5128-5145@ce7b95d
\* anchor txState: model-only — inner `using var tx = tx_guard_begin(...)` state inside outer `using var sock`
\* anchor sockDisposeCnt: kboot_http.k:5140-5145@ce7b95d
\* anchor txDisposeCnt: model-only — count of inner TxGuard rollbacks performed by dispose()
\* anchor cancelRequested: model-only — cancellation signal delivered by parent `tasks::timeout` / `task_select`
VARIABLES taskState, sockOpen, txState, sockDisposeCnt, txDisposeCnt, cancelRequested

vars == <<taskState, sockOpen, txState, sockDisposeCnt, txDisposeCnt, cancelRequested>>

Init ==
    /\ taskState = [t \in Tasks |-> "idle"]
    /\ sockOpen = [t \in Tasks |-> FALSE]
    /\ txState = [t \in Tasks |-> "none"]
    /\ sockDisposeCnt = [t \in Tasks |-> 0]
    /\ txDisposeCnt = [t \in Tasks |-> 0]
    /\ cancelRequested = [t \in Tasks |-> FALSE]

\* anchor OpenSock: kboot_http.k:5128-5145@ce7b95d
OpenSock(t) ==
    /\ taskState[t] = "idle"
    /\ taskState' = [taskState EXCEPT ![t] = "sock_open"]
    /\ sockOpen' = [sockOpen EXCEPT ![t] = TRUE]
    /\ UNCHANGED <<txState, sockDisposeCnt, txDisposeCnt, cancelRequested>>

\* anchor BeginInnerTx: model-only — nested `using var tx` acquired inside outer `using var sock`
BeginInnerTx(t) ==
    /\ taskState[t] = "sock_open"
    /\ ~cancelRequested[t]
    /\ taskState' = [taskState EXCEPT ![t] = "tx_open"]
    /\ txState' = [txState EXCEPT ![t] = "active"]
    /\ UNCHANGED <<sockOpen, sockDisposeCnt, txDisposeCnt, cancelRequested>>

\* anchor SuspendAwait: kboot_http.k:5382-5418@ce7b95d
SuspendAwait(t) ==
    /\ taskState[t] = "tx_open"
    /\ ~cancelRequested[t]
    /\ taskState' = [taskState EXCEPT ![t] = "awaiting"]
    /\ UNCHANGED <<sockOpen, txState, sockDisposeCnt, txDisposeCnt, cancelRequested>>

\* anchor NormalCommit: kboot_http.k:5419-5438@ce7b95d
NormalCommit(t) ==
    /\ taskState[t] = "awaiting"
    /\ ~cancelRequested[t]
    /\ txState' = [txState EXCEPT ![t] = "committed"]
    /\ taskState' = [taskState EXCEPT ![t] = "unwinding_tx"]
    /\ UNCHANGED <<sockOpen, sockDisposeCnt, txDisposeCnt, cancelRequested>>

\* anchor RequestCancel: model-only — outer `tasks::timeout` or `tasks::race` cancels task before commit
RequestCancel(t) ==
    /\ taskState[t] \in {"sock_open", "tx_open", "awaiting"}
    /\ ~cancelRequested[t]
    /\ cancelRequested' = [cancelRequested EXCEPT ![t] = TRUE]
    /\ UNCHANGED <<taskState, sockOpen, txState, sockDisposeCnt, txDisposeCnt>>

\* anchor StartUnwind: kboot_http.k:5382-5418@ce7b95d
StartUnwind(t) ==
    /\ taskState[t] \in {"sock_open", "tx_open", "awaiting"}
    /\ IF txState[t] = "active"
       THEN taskState' = [taskState EXCEPT ![t] = "unwinding_tx"]
       ELSE taskState' = [taskState EXCEPT ![t] = "unwinding_sock"]
    /\ UNCHANGED <<sockOpen, txState, sockDisposeCnt, txDisposeCnt, cancelRequested>>

\* anchor DisposeInnerTx: model-only — LIFO inner `using var tx` dispose runs before outer `using var sock`
DisposeInnerTx(t) ==
    /\ taskState[t] = "unwinding_tx"
    /\ IF txState[t] = "active"
       THEN /\ txState' = [txState EXCEPT ![t] = "rolled_back"]
            /\ txDisposeCnt' = [txDisposeCnt EXCEPT ![t] = txDisposeCnt[t] + 1]
       ELSE /\ UNCHANGED <<txState, txDisposeCnt>>
    /\ taskState' = [taskState EXCEPT ![t] = "unwinding_sock"]
    /\ UNCHANGED <<sockOpen, sockDisposeCnt, cancelRequested>>

\* anchor DisposeOuterSock: kboot_http.k:5140-5145@ce7b95d
DisposeOuterSock(t) ==
    /\ taskState[t] = "unwinding_sock"
    /\ sockOpen[t]
    /\ sockOpen' = [sockOpen EXCEPT ![t] = FALSE]
    /\ sockDisposeCnt' = [sockDisposeCnt EXCEPT ![t] = sockDisposeCnt[t] + 1]
    /\ taskState' = [taskState EXCEPT ![t] = IF cancelRequested[t] THEN "cancelled" ELSE "done"]
    /\ UNCHANGED <<txState, txDisposeCnt, cancelRequested>>

\* anchor IdempotentRedisp: kboot_http.k:5140-5145@ce7b95d
IdempotentRedisp(t) ==
    /\ taskState[t] \in {"done", "cancelled"}
    /\ ~sockOpen[t]
    /\ UNCHANGED vars

Next ==
    \E t \in Tasks :
        \/ OpenSock(t)
        \/ BeginInnerTx(t)
        \/ SuspendAwait(t)
        \/ NormalCommit(t)
        \/ RequestCancel(t)
        \/ StartUnwind(t)
        \/ DisposeInnerTx(t)
        \/ DisposeOuterSock(t)
        \/ IdempotentRedisp(t)

Spec == Init /\ [][Next]_vars

ZeroResourceLeakOnTerminal ==
    \A t \in Tasks :
        taskState[t] \in {"done", "cancelled"} =>
            /\ ~sockOpen[t]
            /\ txState[t] # "active"

DisposeAtMostOnce ==
    \A t \in Tasks :
        /\ sockDisposeCnt[t] <= 1
        /\ txDisposeCnt[t] <= 1

CancelRollsBackUncommittedTx ==
    \A t \in Tasks :
        taskState[t] = "cancelled" => txState[t] # "committed"

LifoDisposalOrder ==
    \A t \in Tasks :
        (~sockOpen[t] /\ taskState[t] # "idle") => txState[t] # "active"

====

---- MODULE DiGraphResolution ----
\* sync: 747d096
\* Promises:
\*  1. NoCycleAccepted: A key already present on the active DFS resolution stack can NEVER be pushed again.
\*  2. StackBounded: Active stack depth never exceeds MaxDepth.
\*  3. OverrideTakesPrecedence: When an @Override exists for a token, production @Provide is NEVER invoked for that token.
\*  4. StackCleanOnDone: When resolution reaches terminal "done" or "aborted", the active stack is empty (len = 0).

EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Keys, OverrideKeys, MaxDepth

\* anchor phase: kboot_config.k:1697-1701@747d096
\* anchor activeStack: kboot_config.k:1755-1776@747d096
\* anchor resolvedViaOverride: kboot_config.k:1824-1837@747d096
\* anchor resolvedViaProd: kboot_config.k:1839-1860@747d096
\* anchor cycleRejected: kboot_config.k:1760-1765@747d096
VARIABLES phase, activeStack, resolvedViaOverride, resolvedViaProd, cycleRejected

vars == <<phase, activeStack, resolvedViaOverride, resolvedViaProd, cycleRejected>>

InSeq(s, x) == \E i \in 1..Len(s) : s[i] = x

Init ==
    /\ phase = "resolving"
    /\ activeStack = <<>>
    /\ resolvedViaOverride = {}
    /\ resolvedViaProd = {}
    /\ cycleRejected = FALSE

\* anchor PushKeyOk: kboot_config.k:1755-1776@747d096
PushKeyOk ==
    /\ phase = "resolving"
    /\ Len(activeStack) < MaxDepth
    /\ \E k \in Keys :
        /\ ~InSeq(activeStack, k)
        /\ activeStack' = Append(activeStack, k)
        /\ UNCHANGED <<phase, resolvedViaOverride, resolvedViaProd, cycleRejected>>

\* anchor PushKeyCycleReject: kboot_config.k:1760-1765@747d096
PushKeyCycleReject ==
    /\ phase = "resolving"
    /\ \E k \in Keys :
        /\ InSeq(activeStack, k)
        /\ cycleRejected' = TRUE
        /\ phase' = "unwinding"
        /\ UNCHANGED <<activeStack, resolvedViaOverride, resolvedViaProd>>

\* anchor ResolveTopWithOverride: kboot_config.k:1824-1837@747d096
ResolveTopWithOverride ==
    /\ phase = "resolving"
    /\ Len(activeStack) > 0
    /\ LET top == activeStack[Len(activeStack)]
       IN /\ top \in OverrideKeys
          /\ resolvedViaOverride' = resolvedViaOverride \union {top}
          /\ activeStack' = SubSeq(activeStack, 1, Len(activeStack) - 1)
          /\ UNCHANGED <<phase, resolvedViaProd, cycleRejected>>

\* anchor ResolveTopWithProd: kboot_config.k:1839-1860@747d096
ResolveTopWithProd ==
    /\ phase = "resolving"
    /\ Len(activeStack) > 0
    /\ LET top == activeStack[Len(activeStack)]
       IN /\ top \notin OverrideKeys
          /\ resolvedViaProd' = resolvedViaProd \union {top}
          /\ activeStack' = SubSeq(activeStack, 1, Len(activeStack) - 1)
          /\ UNCHANGED <<phase, resolvedViaOverride, cycleRejected>>

\* anchor UnwindPop: kboot_config.k:1778-1786@747d096
UnwindPop ==
    /\ phase = "unwinding"
    /\ Len(activeStack) > 0
    /\ activeStack' = SubSeq(activeStack, 1, Len(activeStack) - 1)
    /\ UNCHANGED <<phase, resolvedViaOverride, resolvedViaProd, cycleRejected>>

\* anchor FinishOk: kboot_config.k:1866-1875@747d096
FinishOk ==
    /\ phase = "resolving"
    /\ Len(activeStack) = 0
    /\ phase' = "done"
    /\ UNCHANGED <<activeStack, resolvedViaOverride, resolvedViaProd, cycleRejected>>

\* anchor FinishAborted: kboot_config.k:1778-1786@747d096
FinishAborted ==
    /\ phase = "unwinding"
    /\ Len(activeStack) = 0
    /\ phase' = "aborted"
    /\ UNCHANGED <<activeStack, resolvedViaOverride, resolvedViaProd, cycleRejected>>

\* anchor Done: model-only — absorbing terminal state once session settled
Done ==
    /\ phase \in {"done", "aborted"}
    /\ UNCHANGED vars

Next ==
    \/ PushKeyOk
    \/ PushKeyCycleReject
    \/ ResolveTopWithOverride
    \/ ResolveTopWithProd
    \/ UnwindPop
    \/ FinishOk
    \/ FinishAborted
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"resolving", "unwinding", "done", "aborted"}
    /\ Len(activeStack) <= MaxDepth
    /\ resolvedViaOverride \subseteq Keys
    /\ resolvedViaProd \subseteq Keys
    /\ cycleRejected \in BOOLEAN

NoCycleAccepted ==
    \A i, j \in 1..Len(activeStack) : (i /= j) => (activeStack[i] /= activeStack[j])

StackBounded ==
    Len(activeStack) <= MaxDepth

OverrideTakesPrecedence ==
    (resolvedViaProd \intersect OverrideKeys) = {}

StackCleanOnDone ==
    (phase \in {"done", "aborted"}) => (Len(activeStack) = 0)

====

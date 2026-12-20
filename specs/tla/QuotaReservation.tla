---- MODULE QuotaReservation ----
\* sync: c4fb200
\* Promises:
\*  1. NeverOversold: `used + reserved <= Limit` always holds under concurrent reserve/settle/release/reclaim.
\*  2. ReservedMatchesActiveHolds: `reserved` equals the exact sum of all active `reserved` holds.
\*  3. NonNegativeBalances: `used >= 0`, `reserved >= 0`, and `used + reserved <= Limit`.
\*  4. SettledAtMostOnce: Every reservation transitions from `reserved` to terminal (`settled`/`released`) at most once.

EXTENDS Naturals

CONSTANTS ResIds, Limit, MaxUnit

\* anchor used: kboot_orm.k:5646-5786@c4fb200
\* anchor reserved: kboot_orm.k:5667-5828@c4fb200
\* anchor resState: kboot_orm.k:5667-5828@c4fb200
\* anchor resAmt: kboot_orm.k:5667-5786@c4fb200
\* anchor settleCount: model-only — tracks terminal transitions per reservation ID
VARIABLES used, reserved, resState, resAmt, settleCount

vars == <<used, reserved, resState, resAmt, settleCount>>

RECURSIVE SumActive(_)
SumActive(S) ==
    IF S = {} THEN 0
    ELSE LET r == CHOOSE x \in S : TRUE IN
         (IF resState[r] = "reserved" THEN resAmt[r] ELSE 0) + SumActive(S \ {r})

Init ==
    /\ used = 0
    /\ reserved = 0
    /\ resState = [r \in ResIds |-> "none"]
    /\ resAmt = [r \in ResIds |-> 0]
    /\ settleCount = [r \in ResIds |-> 0]

\* anchor Reserve: kboot_orm.k:5667-5719@c4fb200
Reserve(r, u) ==
    /\ resState[r] = "none"
    /\ u \in 1..MaxUnit
    /\ used + reserved + u <= Limit
    /\ reserved' = reserved + u
    /\ resState' = [resState EXCEPT ![r] = "reserved"]
    /\ resAmt' = [resAmt EXCEPT ![r] = u]
    /\ UNCHANGED <<used, settleCount>>

\* anchor RejectInsufficient: kboot_orm.k:5694-5697@c4fb200
RejectInsufficient(r, u) ==
    /\ resState[r] = "none"
    /\ u \in 1..MaxUnit
    /\ used + reserved + u > Limit
    /\ UNCHANGED vars

\* anchor Settle: kboot_orm.k:5722-5786@c4fb200
Settle(r, actual) ==
    /\ resState[r] = "reserved"
    /\ actual \in 0..resAmt[r]
    /\ reserved' = reserved - resAmt[r]
    /\ used' = used + actual
    /\ resState' = [resState EXCEPT ![r] = "settled"]
    /\ settleCount' = [settleCount EXCEPT ![r] = settleCount[r] + 1]
    /\ UNCHANGED <<resAmt>>

\* anchor ReleaseOrReclaim: kboot_orm.k:5789-5847@c4fb200
ReleaseOrReclaim(r) ==
    /\ resState[r] = "reserved"
    /\ reserved' = reserved - resAmt[r]
    /\ resState' = [resState EXCEPT ![r] = "released"]
    /\ settleCount' = [settleCount EXCEPT ![r] = settleCount[r] + 1]
    /\ UNCHANGED <<used, resAmt>>

\* anchor ReplayTerminal: kboot_orm.k:5678-5685@c4fb200
ReplayTerminal(r) ==
    /\ resState[r] \in {"settled", "released"}
    /\ UNCHANGED vars

Next ==
    \/ \E r \in ResIds, u \in 1..MaxUnit : Reserve(r, u)
    \/ \E r \in ResIds, u \in 1..MaxUnit : RejectInsufficient(r, u)
    \/ \E r \in ResIds, a \in 0..MaxUnit : Settle(r, a)
    \/ \E r \in ResIds : ReleaseOrReclaim(r)
    \/ \E r \in ResIds : ReplayTerminal(r)

Spec == Init /\ [][Next]_vars

NeverOversold ==
    used + reserved <= Limit

ReservedMatchesActiveHolds ==
    reserved = SumActive(ResIds)

NonNegativeBalances ==
    /\ used >= 0
    /\ reserved >= 0

SettledAtMostOnce ==
    \A r \in ResIds : settleCount[r] <= 1

====

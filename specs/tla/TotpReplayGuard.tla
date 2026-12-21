---- MODULE TotpReplayGuard ----
\* sync: a1618e0
\* Promises:
\*  1. NoCodeReplay: No TOTP time-step can ever be accepted twice (even across overlapping skew windows).
\*  2. MonotonicLastStep: lastUsedStep is strictly increasing across every accepted TOTP verification.
\*  3. RecoveryCodeSingleUse: Each single-use MFA recovery code slot can be redeemed at most once.

EXTENDS Naturals, FiniteSets

CONSTANTS MaxStep, Skew, NumRecoveryCodes

\* anchor nowStep: model-only — current 30-second TOTP time-step on the server clock
\* anchor lastUsedStep: kboot_auth.k:2056-2085@a1618e0
\* anchor acceptedSteps: kboot_auth.k:2065-2082@a1618e0
\* anchor replayCount: model-only — counts any illegal duplicate acceptance of a TOTP step
\* anchor usedCodes: kboot_auth.k:2112-2129@a1618e0
\* anchor recoveryRedeemCount: model-only — counts total successful recovery code redemptions
VARIABLES nowStep, lastUsedStep, acceptedSteps, replayCount, usedCodes, recoveryRedeemCount

vars == <<nowStep, lastUsedStep, acceptedSteps, replayCount, usedCodes, recoveryRedeemCount>>

CodeIds == 1..NumRecoveryCodes

Init ==
    /\ nowStep = 1
    /\ lastUsedStep = 0
    /\ acceptedSteps = {}
    /\ replayCount = 0
    /\ usedCodes = {}
    /\ recoveryRedeemCount = 0

\* anchor AdvanceClock: model-only — advances server clock by one 30s TOTP step
AdvanceClock ==
    /\ nowStep < MaxStep
    /\ nowStep' = nowStep + 1
    /\ UNCHANGED <<lastUsedStep, acceptedSteps, replayCount, usedCodes, recoveryRedeemCount>>

\* anchor VerifyTotpAccept: kboot_auth.k:2056-2085@a1618e0
VerifyTotpAccept ==
    \E s \in 1..MaxStep :
        /\ s + Skew >= nowStep
        /\ s <= nowStep + Skew
        /\ s > lastUsedStep
        /\ lastUsedStep' = s
        /\ acceptedSteps' = acceptedSteps \union {s}
        /\ replayCount' = IF s \in acceptedSteps THEN replayCount + 1 ELSE replayCount
        /\ UNCHANGED <<nowStep, usedCodes, recoveryRedeemCount>>

\* anchor VerifyTotpRejectReplay: kboot_auth.k:2065-2085@a1618e0
VerifyTotpRejectReplay ==
    \E s \in 1..MaxStep :
        /\ s + Skew >= nowStep
        /\ s <= nowStep + Skew
        /\ s <= lastUsedStep
        /\ UNCHANGED vars

\* anchor ConsumeRecoveryCode: kboot_auth.k:2112-2129@a1618e0
ConsumeRecoveryCode ==
    \E c \in CodeIds :
        /\ c \notin usedCodes
        /\ usedCodes' = usedCodes \union {c}
        /\ recoveryRedeemCount' = recoveryRedeemCount + 1
        /\ UNCHANGED <<nowStep, lastUsedStep, acceptedSteps, replayCount>>

\* anchor RejectUsedRecoveryCode: kboot_auth.k:2112-2129@a1618e0
RejectUsedRecoveryCode ==
    \E c \in CodeIds :
        /\ c \in usedCodes
        /\ UNCHANGED vars

\* anchor Done: model-only — terminal stuttering step when clock reached MaxStep and codes exhausted
Done ==
    /\ nowStep = MaxStep
    /\ usedCodes = CodeIds
    /\ UNCHANGED vars

Next ==
    \/ AdvanceClock
    \/ VerifyTotpAccept
    \/ VerifyTotpRejectReplay
    \/ ConsumeRecoveryCode
    \/ RejectUsedRecoveryCode
    \/ Done

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ nowStep \in 1..MaxStep
    /\ lastUsedStep \in 0..MaxStep
    /\ acceptedSteps \subseteq (1..MaxStep)
    /\ replayCount \in Nat
    /\ usedCodes \subseteq CodeIds
    /\ recoveryRedeemCount \in 0..NumRecoveryCodes

NoCodeReplay ==
    replayCount = 0

MonotonicLastStep ==
    \A s \in acceptedSteps : s <= lastUsedStep

RecoveryCodeSingleUse ==
    recoveryRedeemCount = Cardinality(usedCodes)

====

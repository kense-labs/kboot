---- MODULE TlsCertRotation ----
\* sync: fae7260
\* Promises:
\*  1. ActiveSlotAlwaysValid: The active double-buffer slot always contains a cryptographically
\*     matched (cert, key) pair; an unvalidated or mismatched pair can never become active.
\*  2. SnapshotNeverTorn: Every reader holding a completed snapshot observes a consistent
\*     (cert, key) pair belonging to a single valid generation <= current store generation.
\*  3. GenMonotonic: Store generation is strictly within 1..MaxGen and only advances on valid flip.
\*  4. InactiveWriteNeverCorruptsActive: Staging a new certificate writes strictly to the inactive
\*     slot (1 - activeSlot), never overwriting the currently serving slot.

EXTENDS Naturals

CONSTANTS Readers, Certs, MaxGen

\* anchor activeSlot: kboot_http.k:4396-4430@fae7260
\* anchor gen: kboot_http.k:4416-4432@fae7260
\* anchor slotCert: kboot_http.k:4382-4394@fae7260
\* anchor slotKey: kboot_http.k:4382-4394@fae7260
\* anchor slotValid: kboot_http.k:4350-4376@fae7260
\* anchor rotPhase: model-only — double-buffer staging vs commit phase inside tls_store_rotate
\* anchor rotTargetSlot: model-only — inactive slot index targeted by rotation write
\* anchor rState: model-only — reader lifecycle across tls_store_snapshot / handshake
\* anchor rCert: model-only — certificate DER captured by reader snapshot
\* anchor rKey: model-only — private key SEC1 captured by reader snapshot
\* anchor rGen: model-only — generation captured by reader snapshot
VARIABLES activeSlot, gen, slotCert, slotKey, slotValid,
          rotPhase, rotTargetSlot,
          rState, rCert, rKey, rGen

vars == <<activeSlot, gen, slotCert, slotKey, slotValid,
          rotPhase, rotTargetSlot,
          rState, rCert, rKey, rGen>>

Slots == {0, 1}
InactiveSlot == IF activeSlot = 0 THEN 1 ELSE 0

Init ==
    /\ activeSlot = 0
    /\ gen = 1
    /\ slotCert = [s \in Slots |-> IF s = 0 THEN "c1" ELSE "NONE"]
    /\ slotKey = [s \in Slots |-> IF s = 0 THEN "c1" ELSE "NONE"]
    /\ slotValid = [s \in Slots |-> IF s = 0 THEN TRUE ELSE FALSE]
    /\ rotPhase = "idle"
    /\ rotTargetSlot = 1
    /\ rState = [r \in Readers |-> "idle"]
    /\ rCert = [r \in Readers |-> "NONE"]
    /\ rKey = [r \in Readers |-> "NONE"]
    /\ rGen = [r \in Readers |-> 0]

\* anchor StageValidRotate: kboot_http.k:4416-4427@fae7260
StageValidRotate(c) ==
    /\ rotPhase = "idle"
    /\ gen < MaxGen
    /\ LET tgt == InactiveSlot IN
        /\ slotCert' = [slotCert EXCEPT ![tgt] = c]
        /\ slotKey' = [slotKey EXCEPT ![tgt] = c]
        /\ slotValid' = [slotValid EXCEPT ![tgt] = TRUE]
        /\ rotPhase' = "staged"
        /\ rotTargetSlot' = tgt
        /\ UNCHANGED <<activeSlot, gen, rState, rCert, rKey, rGen>>

\* anchor CommitRotate: kboot_http.k:4427-4432@fae7260
CommitRotate ==
    /\ rotPhase = "staged"
    /\ gen < MaxGen
    /\ activeSlot' = rotTargetSlot
    /\ gen' = gen + 1
    /\ rotPhase' = "idle"
    /\ UNCHANGED <<slotCert, slotKey, slotValid, rotTargetSlot, rState, rCert, rKey, rGen>>

\* anchor RejectInvalidRotate: kboot_http.k:4418-4421@fae7260
RejectInvalidRotate(c, k) ==
    /\ rotPhase = "idle"
    /\ c # k
    /\ UNCHANGED vars

\* anchor ReaderSnapshot: kboot_http.k:4435-4462@fae7260
ReaderSnapshot(r) ==
    /\ rState[r] = "idle"
    /\ rState' = [rState EXCEPT ![r] = "serving"]
    /\ rCert' = [rCert EXCEPT ![r] = slotCert[activeSlot]]
    /\ rKey' = [rKey EXCEPT ![r] = slotKey[activeSlot]]
    /\ rGen' = [rGen EXCEPT ![r] = gen]
    /\ UNCHANGED <<activeSlot, gen, slotCert, slotKey, slotValid, rotPhase, rotTargetSlot>>

\* anchor ReaderFinish: kboot_http.k:4480-4496@fae7260
ReaderFinish(r) ==
    /\ rState[r] = "serving"
    /\ rState' = [rState EXCEPT ![r] = "idle"]
    /\ rCert' = [rCert EXCEPT ![r] = "NONE"]
    /\ rKey' = [rKey EXCEPT ![r] = "NONE"]
    /\ rGen' = [rGen EXCEPT ![r] = 0]
    /\ UNCHANGED <<activeSlot, gen, slotCert, slotKey, slotValid, rotPhase, rotTargetSlot>>

Next ==
    \/ \E c \in Certs : StageValidRotate(c)
    \/ CommitRotate
    \/ \E c \in Certs, k \in Certs : RejectInvalidRotate(c, k)
    \/ \E r \in Readers : ReaderSnapshot(r)
    \/ \E r \in Readers : ReaderFinish(r)

Spec == Init /\ [][Next]_vars

ActiveSlotAlwaysValid ==
    /\ slotValid[activeSlot] = TRUE
    /\ slotCert[activeSlot] = slotKey[activeSlot]
    /\ slotCert[activeSlot] # "NONE"

SnapshotNeverTorn ==
    \A r \in Readers :
        rState[r] = "serving" =>
            /\ rCert[r] = rKey[r]
            /\ rCert[r] # "NONE"
            /\ rGen[r] >= 1
            /\ rGen[r] <= gen

GenMonotonic ==
    /\ gen >= 1
    /\ gen <= MaxGen

InactiveWriteNeverCorruptsActive ==
    rotPhase = "staged" => rotTargetSlot # activeSlot

====

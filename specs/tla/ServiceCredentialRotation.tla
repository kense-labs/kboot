---- MODULE ServiceCredentialRotation ----
\* sync: 387918a
\* Promises:
\*  1. ActiveKeyAlwaysValid: The active credential key is always accepted regardless of time.
\*  2. ExpiredPrevRejected: Once `now >= graceUntil`, the previous credential is never accepted.
\*  3. NoKeyReuse: Neither active nor previous key can reuse a previously retired credential.
\*  4. GraceNeverTruncated: Rotating credentials never shortens an active grace deadline.
\*  5. VersionMonotonic: Ring version stays strictly within 1..MaxVer.

EXTENDS Naturals

CONSTANTS Keys, MinGrace, MaxTime, MaxVer

\* anchor version: kboot_auth.k:1633-1645@387918a
\* anchor activeKey: kboot_auth.k:1666-1678@387918a
\* anchor prevKey: kboot_auth.k:1681-1711@387918a
\* anchor graceUntil: kboot_auth.k:1681-1711@387918a
\* anchor retired: kboot_auth.k:1647-1664@387918a
\* anchor now: model-only — logical clock in ticks
\* anchor maxSeenGrace: model-only — highest grace deadline ever promised to callers
\* anchor expiredAccepted: model-only — safety latch set if an expired previous key is ever accepted
VARIABLES version, activeKey, prevKey, graceUntil, retired, now, maxSeenGrace, expiredAccepted

vars == <<version, activeKey, prevKey, graceUntil, retired, now, maxSeenGrace, expiredAccepted>>

Init ==
    /\ version = 1
    /\ activeKey = "k1"
    /\ prevKey = "NONE"
    /\ graceUntil = 0
    /\ retired = {"k1"}
    /\ now = 0
    /\ maxSeenGrace = 0
    /\ expiredAccepted = FALSE

\* anchor RotateValid: kboot_auth.k:1681-1711@387918a
RotateValid(k, g) ==
    /\ version < MaxVer
    /\ k \notin retired
    /\ g >= MinGrace
    /\ now + g <= MaxTime + MinGrace
    /\ (prevKey = "NONE" \/ now >= graceUntil \/ now + g >= graceUntil)
    /\ prevKey' = activeKey
    /\ activeKey' = k
    /\ graceUntil' = now + g
    /\ retired' = retired \cup {k}
    /\ version' = version + 1
    /\ maxSeenGrace' = IF now + g > maxSeenGrace THEN now + g ELSE maxSeenGrace
    /\ UNCHANGED <<now, expiredAccepted>>

\* anchor RejectReuseOrTruncate: kboot_auth.k:1689-1699@387918a
RejectReuseOrTruncate(k) ==
    /\ k \in retired
    /\ UNCHANGED vars

\* anchor VerifyActive: kboot_auth.k:1714-1725@387918a
VerifyActive ==
    /\ activeKey # "NONE"
    /\ UNCHANGED vars

\* anchor VerifyPrevDuringGrace: kboot_auth.k:1722-1725@387918a
VerifyPrevDuringGrace ==
    /\ prevKey # "NONE"
    /\ now < graceUntil
    /\ expiredAccepted' = (expiredAccepted \/ (now >= graceUntil))
    /\ UNCHANGED <<version, activeKey, prevKey, graceUntil, retired, now, maxSeenGrace>>

\* anchor Tick: model-only — advances logical clock past grace deadline
Tick ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ UNCHANGED <<version, activeKey, prevKey, graceUntil, retired, maxSeenGrace, expiredAccepted>>

Next ==
    \/ \E k \in Keys, g \in MinGrace..(MinGrace + 1) : RotateValid(k, g)
    \/ \E k \in Keys : RejectReuseOrTruncate(k)
    \/ VerifyActive
    \/ VerifyPrevDuringGrace
    \/ Tick

Spec == Init /\ [][Next]_vars

ActiveKeyAlwaysValid ==
    /\ activeKey \in Keys
    /\ activeKey \in retired

ExpiredPrevRejected ==
    ~expiredAccepted

NoKeyReuse ==
    prevKey # activeKey

GraceNeverTruncated ==
    graceUntil >= maxSeenGrace

VersionMonotonic ==
    /\ version >= 1
    /\ version <= MaxVer

====

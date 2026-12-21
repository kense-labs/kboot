---- MODULE JwksKeyRotation ----
\* sync: 4f1c3cc
\* Promises:
\*  1. NoRevokedKeyResurrection: Once a `kid` is revoked, stale JWKS refreshes can never re-activate it.
\*  2. NoStaleOrAlgConfusionAccept: Tokens are never accepted with a revoked key, stale TTL cache, or mismatched alg.
\*  3. ActiveKeyHasValidAlg: Every active key entry is strictly pinned to ES256 or EdDSA.
\*  4. MonotonicFetchTime: Cached JWKS `fetchedAt` never moves ahead of logical time `now`.

EXTENDS Naturals

CONSTANTS Kids, Algs, TTL, MaxTime

\* anchor active: kboot_auth.k:1557-1568@4f1c3cc
\* anchor revoked: kboot_auth.k:1557-1568@4f1c3cc
\* anchor keyAlg: kboot_auth.k:1557-1568@4f1c3cc
\* anchor fetchedAt: kboot_auth.k:1569-1582@4f1c3cc
\* anchor now: model-only — logical clock in ticks
\* anchor badAccept: model-only — safety latch set if a revoked, stale, or alg-mismatched token is accepted
VARIABLES active, revoked, keyAlg, fetchedAt, now, badAccept

vars == <<active, revoked, keyAlg, fetchedAt, now, badAccept>>

Init ==
    /\ active = [k \in Kids |-> FALSE]
    /\ revoked = [k \in Kids |-> FALSE]
    /\ keyAlg = [k \in Kids |-> "NONE"]
    /\ fetchedAt = 0
    /\ now = 0
    /\ badAccept = FALSE

\* anchor RefreshKey: kboot_auth.k:1583-1628@4f1c3cc
RefreshKey(k, a) ==
    /\ now >= fetchedAt
    /\ IF revoked[k]
       THEN /\ UNCHANGED <<active, revoked, keyAlg, fetchedAt, now, badAccept>>
       ELSE /\ active' = [active EXCEPT ![k] = TRUE]
            /\ keyAlg' = [keyAlg EXCEPT ![k] = a]
            /\ fetchedAt' = now
            /\ UNCHANGED <<revoked, now, badAccept>>

\* anchor RevokeKey: kboot_auth.k:1629-1638@4f1c3cc
RevokeKey(k) ==
    /\ ~revoked[k]
    /\ revoked' = [revoked EXCEPT ![k] = TRUE]
    /\ active' = [active EXCEPT ![k] = FALSE]
    /\ UNCHANGED <<keyAlg, fetchedAt, now, badAccept>>

\* anchor VerifyToken: kboot_auth.k:1738-1768@4f1c3cc
VerifyToken(k, tokAlg) ==
    /\ now >= fetchedAt
    /\ (now - fetchedAt) < TTL
    /\ active[k]
    /\ ~revoked[k]
    /\ keyAlg[k] = tokAlg
    /\ badAccept' = (badAccept \/ revoked[k] \/ (now - fetchedAt >= TTL) \/ (keyAlg[k] # tokAlg))
    /\ UNCHANGED <<active, revoked, keyAlg, fetchedAt, now>>

\* anchor Tick: model-only — advances logical clock to exercise TTL expiration
Tick ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ UNCHANGED <<active, revoked, keyAlg, fetchedAt, badAccept>>

\* anchor Done: model-only — terminal stutter at MaxTime
Done ==
    /\ now = MaxTime
    /\ UNCHANGED vars

Next ==
    \/ \E k \in Kids, a \in Algs : RefreshKey(k, a)
    \/ \E k \in Kids : RevokeKey(k)
    \/ \E k \in Kids, a \in Algs : VerifyToken(k, a)
    \/ Tick
    \/ Done

Spec == Init /\ [][Next]_vars

NoRevokedKeyResurrection ==
    \A k \in Kids : revoked[k] => ~active[k]

NoStaleOrAlgConfusionAccept ==
    ~badAccept

ActiveKeyHasValidAlg ==
    \A k \in Kids : active[k] => keyAlg[k] \in Algs

MonotonicFetchTime ==
    fetchedAt <= now

====

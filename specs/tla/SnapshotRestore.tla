---- MODULE SnapshotRestore ----
EXTENDS Naturals, FiniteSets

CONSTANT Workers
VARIABLES phase, owner, opened, image, close_pending
vars == <<phase, owner, opened, image, close_pending>>

Init ==
    /\ phase = [w \in Workers |-> "request"]
    /\ owner = 0
    /\ opened = TRUE
    /\ image = "original"
    /\ close_pending = TRUE

\* db_restore_from_file acquires the per-slot mutex before releasing the pool lock.
Acquire(w) ==
    /\ phase[w] = "request"
    /\ owner = 0
    /\ owner' = IF opened THEN w ELSE 0
    /\ phase' = [phase EXCEPT ![w] = IF opened THEN "validate" ELSE "done"]
    /\ UNCHANGED <<opened, image, close_pending>>

\* snapshot_valid pins the validated source transaction until the backup finishes.
Validate(w) ==
    /\ phase[w] = "validate"
    /\ \E result \in {"valid", "invalid"} : phase' = [phase EXCEPT ![w] = result]
    /\ UNCHANGED <<owner, opened, image, close_pending>>

\* The SQLite backup succeeds atomically or leaves the previous image in place.
Finish(w) ==
    /\ phase[w] \in {"valid", "invalid"}
    /\ image' \in IF phase[w] = "valid" THEN {image, "verified"} ELSE {image}
    /\ phase' = [phase EXCEPT ![w] = "release"]
    /\ UNCHANGED <<owner, opened, close_pending>>

Release(w) ==
    /\ phase[w] = "release"
    /\ owner' = 0
    /\ phase' = [phase EXCEPT ![w] = "done"]
    /\ UNCHANGED <<opened, image, close_pending>>

\* sqlite_close_raw waits on the same mutex before retiring the connection.
Close ==
    /\ close_pending
    /\ owner = 0
    /\ opened' = FALSE
    /\ close_pending' = FALSE
    /\ UNCHANGED <<owner, phase, image>>

Progress == Close \/ (\E w \in Workers : Acquire(w) \/ Validate(w) \/ Finish(w) \/ Release(w))
Done == /\ ~close_pending
        /\ \A w \in Workers : phase[w] = "done"
Next == Progress \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Progress)
PinnedHandle == \A w \in Workers :
    phase[w] \in {"validate", "valid", "invalid", "release"} => (opened /\ owner = w)
OnlyVerifiedImages == image \in {"original", "verified"}
EventualRelease == <>Done
====

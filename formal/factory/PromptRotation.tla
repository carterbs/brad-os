--------------------------- MODULE PromptRotation ---------------------------
EXTENDS Naturals, Contract

\* Offline same-base migration. fault classifies the concrete rejection
\* fences; rollback files and the journal are compared to the approved subject.
\* "staged" is a private SQL transaction: the old pin remains observable.
CONSTANT Faults
VARIABLES before, pin, historical, snapshot, replay, fault, phase
vars == <<before, pin, historical, snapshot, replay, fault, phase>>
Protected == <<before, historical, snapshot, replay, fault>>
Init ==
    /\ before \in {"old", "new", "other"}
    /\ pin = before
    /\ replay \in 0..1
    /\ snapshot = replay
    /\ historical = "original"
    /\ fault \in Faults
    /\ phase = "start"

Reviewable ==
    /\ before = "old"
    /\ fault \notin {"scope", "quiescence", "backup"}
Stageable ==
    /\ Reviewable
    /\ fault \notin {"approval", "concurrent"}
CanCommit ==
    /\ Stageable
    /\ fault \notin {"protection", "projection"}

Review ==
    /\ phase = "start"
    /\ phase' = IF Reviewable THEN "reviewed" ELSE "rejected"
    /\ UNCHANGED <<pin, Protected>>
Stage ==
    /\ phase = "reviewed"
    /\ phase' = IF Stageable THEN "staged" ELSE "rejected"
    /\ UNCHANGED <<pin, Protected>>
CommitOrRollback ==
    /\ phase = "staged"
    /\ phase' = IF CanCommit THEN "committed" ELSE "rejected"
    /\ pin' = IF CanCommit THEN "new" ELSE before
    /\ UNCHANGED Protected
Next == Review \/ Stage \/ CommitOrRollback \/ UNCHANGED vars

\* Negative control: make the rollback/projection recheck advisory.
UnsafeCommit ==
    /\ phase = "staged" /\ fault = "protection"
    /\ phase' = "committed" /\ pin' = "new"
    /\ UNCHANGED Protected
UnsafeNext == Next \/ UnsafeCommit

Safety ==
    /\ historical = "original" /\ snapshot = replay
    /\ (phase = "committed" => CanCommit /\ pin = "new")
    /\ (phase # "committed" => pin = before)
=============================================================================

------------------------ MODULE CandidateDrift ---------------------------
EXTENDS Naturals

CONSTANT Fault

VARIABLES main, exactRef, sourceAncestor, appended, revision, owner,
          proof, ci, healthy, prior, writes, delivered, online

vars == <<main, exactRef, sourceAncestor, appended, revision, owner,
          proof, ci, healthy, prior, writes, delivered, online>>

Revisions == 0..1
None == 2
Promoted(r) == 2 + r

\* Requalification keeps the exact frozen source as an ancestor and changes
\* the expected main, candidate head, and tree. The fresh revision stands
\* for all three new identities. Archive sets retain committed observations.
Current == main = revision /\ exactRef /\ sourceAncestor
Cleared == proof = revision /\ ci = revision
Armed(r) == prior[r] = "armed"

Init ==
    /\ main = 0
    /\ exactRef = TRUE
    /\ sourceAncestor = TRUE
    /\ appended = FALSE
    /\ revision = 0
    /\ owner = None
    /\ proof = None
    /\ ci = None
    /\ healthy = TRUE
    /\ prior = [r \in Revisions |-> "unarmed"]
    /\ writes = {}
    /\ delivered = None
    /\ online = TRUE

AppendIntegration ==
    /\ ~appended
    /\ appended' = TRUE
    /\ UNCHANGED <<main, exactRef, sourceAncestor, revision, owner,
                   proof, ci, healthy, prior, writes, delivered, online>>

\* An ordinary append leaves the source valid. A rewrite that removes the
\* verified prefix, movement of the candidate ref, or an unrelated main update
\* can happen between trusted observations and an attempted effect.
Drift ==
    /\ delivered = None
    /\ main # Promoted(revision)
    /\ \/ /\ main = 0
          /\ main' = 1
          /\ UNCHANGED <<exactRef, sourceAncestor>>
       \/ /\ exactRef
          /\ exactRef' = FALSE
          /\ UNCHANGED <<main, sourceAncestor>>
       \/ /\ sourceAncestor
          /\ sourceAncestor' = FALSE
          /\ UNCHANGED <<main, exactRef>>
    /\ UNCHANGED <<appended, revision, owner, proof, ci, healthy,
                   prior, writes, delivered, online>>

ObserveDrift ==
    /\ online /\ ~Current /\ main # Promoted(revision)
    /\ healthy
    /\ healthy' = FALSE
    /\ proof' = IF Fault = "keep-stale-qa" THEN proof ELSE None
    /\ ci' = None
    /\ UNCHANGED <<main, exactRef, sourceAncestor, appended, revision,
                   owner, prior, writes, delivered, online>>

\* The fence disables result admission, but only an authenticated stop
\* observation retires existing ownership.
ObserveStopped ==
    /\ online /\ ~healthy /\ owner # None
    /\ owner' = None
    /\ UNCHANGED <<main, exactRef, sourceAncestor, appended, revision,
                   proof, ci, healthy, prior, writes, delivered, online>>

\* This stands for authenticated readback proving the old intent had no
\* effect and can no longer succeed. The persisted action is retained.
ReconcileRejected ==
    /\ online /\ main = 1 /\ revision = 0 /\ Armed(0)
    /\ prior' = [prior EXCEPT ![0] = "rejected"]
    /\ UNCHANGED <<main, exactRef, sourceAncestor, appended, revision, owner,
                   proof, ci, healthy, writes, delivered, online>>

Requalify ==
    /\ online /\ ~healthy
    /\ owner = None \/ Fault = "abandon-owner"
    /\ revision = 0 /\ main = 1 /\ exactRef /\ sourceAncestor
    /\ ~Armed(0) \/ Fault = "skip-reconciliation"
    /\ revision' = 1
    /\ proof' = None
    /\ ci' = None
    /\ healthy' = FALSE
    /\ UNCHANGED <<main, exactRef, sourceAncestor, appended, owner,
                   prior, writes, delivered, online>>

\* Requalification cannot reuse old QA or CI. Owner epochs and attested
\* observations are generation-bound. Health resumes with fresh CI.
CheckCI(r) ==
    /\ online /\ Current /\ r = revision
    /\ ci' = r
    /\ healthy' = TRUE
    /\ UNCHANGED <<main, exactRef, sourceAncestor, appended, revision, owner,
                   proof, prior, writes, delivered, online>>

Assign ==
    /\ online /\ healthy /\ Current /\ prior[revision] = "unarmed"
    /\ owner = None /\ proof = None
    /\ owner' = revision
    /\ UNCHANGED <<main, exactRef, sourceAncestor, appended, revision, proof,
                   ci, healthy, prior, writes, delivered, online>>

Report(r) ==
    /\ online /\ Current /\ r = owner /\ r = revision
    /\ owner' = None
    /\ proof' = r
    /\ UNCHANGED <<main, exactRef, sourceAncestor, appended, revision, ci,
                   healthy, prior, writes, delivered, online>>

Arm ==
    /\ online /\ Current /\ healthy /\ Cleared
    /\ prior[revision] = "unarmed"
    /\ prior' = [prior EXCEPT ![revision] = "armed"]
    /\ UNCHANGED <<main, exactRef, sourceAncestor, appended, revision, owner,
                   proof, ci, healthy, writes, delivered, online>>

Write ==
    /\ Armed(revision)
    /\ Current
    /\ main' = Promoted(revision)
    /\ writes' = writes \cup {revision}
    /\ UNCHANGED <<exactRef, sourceAncestor, appended, revision, owner,
                   proof, ci, healthy, prior, delivered, online>>

Confirm ==
    /\ online
    /\ main = Promoted(revision) /\ Armed(revision)
    /\ delivered' = revision
    /\ prior' = [prior EXCEPT ![revision] = "confirmed"]
    /\ UNCHANGED <<main, exactRef, sourceAncestor, appended, revision, owner,
                   proof, ci, healthy, writes, online>>

Restart ==
    /\ online' = ~online
    /\ UNCHANGED <<main, exactRef, sourceAncestor, appended, revision, owner,
                   proof, ci, healthy, prior, writes, delivered>>

Next ==
    \/ AppendIntegration
    \/ Drift
    \/ ObserveDrift
    \/ ObserveStopped
    \/ ReconcileRejected
    \/ Requalify
    \/ \E r \in Revisions : CheckCI(r) \/ Report(r)
    \/ Assign
    \/ Arm
    \/ Write
    \/ Confirm
    \/ Restart

Spec == Init /\ [][Next]_vars

Ownership == owner = None \/ owner = revision

FreshAfterDrift ==
    /\ ~healthy => (proof = None /\ ci = None)
    /\ proof = None \/ proof = revision
    /\ ci = None \/ ci = revision

OutstandingWrite ==
    /\ revision = 1 => ~Armed(0)
    /\ \A r \in writes :
         /\ r = revision
         /\ main = Promoted(r)
         /\ exactRef /\ sourceAncestor
         /\ Cleared
    /\ delivered # None =>
         /\ delivered \in writes
         /\ prior[delivered] = "confirmed"
===========================================================================

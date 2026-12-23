------------------------ MODULE Reconcile ------------------------
EXTENDS Naturals, Contract
ASSUME /\ "Reconciler" \in Actor /\ "ReconcileIssueHead" \in Command
CONSTANT CheckRetained
VARIABLES phase, tip, head, invalidated, actor, guards, moved, mode
vars == <<phase, tip, head, invalidated, actor, guards, moved, mode>>
\* Current version and intent, quiescent owner, PR identity, protection, ordered parents, fixed integration pin and ref.
\* A divergent tip additionally requires the blocked attempt chain, exact
\* published ref and identical scoped merges of both inputs onto integration.
\* RevisionCarry additionally requires prior verified same-intent graph and
\* an exact owner-approved two-conflict mechanical resolution. It preserves
\* the stopped Code task and requires new worker QA after confirmation.
\* Projected uses the recorded issue tip. The journaled assignment and
\* independently reconstructed snapshot, paths and QA must all agree.
\* CarriedQA starts with an already published evidence-only child. A confirmed
\* carry, exact Check and rejected Publish, unchanged inherited paths and
\* fresh proposal QA are required before the host can claim it.
\* Continued requires two unpublished bound stops on the same retained
\* tree and a fresh tested proposal on a later protected integration base.
OldTip == IF mode \in {"Ordinary","Projected","UnverifiedProjection"} THEN "Old" ELSE "Published"
Init == /\ mode \in {"Ordinary","Verified","Unverified","VerifiedCarry","UnverifiedCarry","Projected","UnverifiedProjection","CarriedQA","UnverifiedQA","Continued","UnverifiedContinuation"}
        /\ phase = "Held" /\ tip = OldTip /\ head = "Old"
        /\ invalidated = FALSE /\ moved = FALSE
        /\ actor \in Actor /\ guards \in [1..6 -> BOOLEAN]
Next ==
    \/ /\ phase = "Held" /\ tip = OldTip /\ ~moved
       /\ actor = "Reconciler" /\ (\A k \in 1..6 : guards[k])
       /\ (~CheckRetained \/ mode \notin {"Unverified","UnverifiedCarry","UnverifiedProjection","UnverifiedQA","UnverifiedContinuation"})
       /\ phase' = "Claimed" /\ UNCHANGED <<tip,head,invalidated,actor,guards,moved,mode>>
    \/ /\ phase = "Claimed" /\ tip = OldTip /\ tip' = "Other"
       /\ UNCHANGED <<phase,head,invalidated,actor,guards,moved,mode>>
    \/ /\ phase = "Claimed" /\ tip = OldTip /\ ~moved /\ tip' = "Both"
       /\ UNCHANGED <<phase,head,invalidated,actor,guards,moved,mode>>
    \/ /\ phase = "Claimed" /\ tip = "Both"
       /\ phase' = "Confirmed" /\ head' = "Both" /\ invalidated' = TRUE
       /\ UNCHANGED <<tip,actor,guards,moved,mode>>
    \/ /\ ~moved /\ moved' = TRUE /\ UNCHANGED <<phase,tip,head,invalidated,actor,guards,mode>>
    \/ UNCHANGED vars
Safety == /\ ((head = "Both") <=> (phase = "Confirmed"))
          /\ ((phase = "Confirmed") => (tip = "Both" /\ invalidated))
          /\ ((tip = "Other") => head = "Old")
          /\ ((phase # "Held") => (actor = "Reconciler" /\ FALSE \notin {guards[k]:k \in 1..6}))
          /\ (mode \in {"Unverified","UnverifiedCarry","UnverifiedProjection","UnverifiedQA","UnverifiedContinuation"} => phase = "Held")
====================================================================

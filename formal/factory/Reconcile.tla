------------------------ MODULE Reconcile ------------------------
EXTENDS Naturals, Contract
ASSUME /\ "Reconciler" \in Actor /\ "ReconcileIssueHead" \in Command
CONSTANT CheckRetained
VARIABLES phase, tip, head, invalidated, actor, guards, moved, mode
vars == <<phase, tip, head, invalidated, actor, guards, moved, mode>>
\* Current version and intent, quiescent owner, PR identity, protection, ordered parents, fixed integration pin and ref.
\* A divergent tip additionally requires the blocked attempt chain, exact
\* published ref and identical scoped merges of both inputs onto integration.
OldTip == IF mode = "Ordinary" THEN "Old" ELSE "Published"
Init == /\ mode \in {"Ordinary","Verified","Unverified"}
        /\ phase = "Held" /\ tip = OldTip /\ head = "Old"
        /\ invalidated = FALSE /\ moved = FALSE
        /\ actor \in Actor /\ guards \in [1..6 -> BOOLEAN]
Next ==
    \/ /\ phase = "Held" /\ tip = OldTip /\ ~moved
       /\ actor = "Reconciler" /\ (\A k \in 1..6 : guards[k])
       /\ (~CheckRetained \/ mode # "Unverified")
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
          /\ (mode = "Unverified" => phase = "Held")
====================================================================

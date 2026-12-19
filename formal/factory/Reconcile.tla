------------------------ MODULE Reconcile ------------------------
EXTENDS Naturals, Contract
ASSUME /\ "Reconciler" \in Actor /\ "ReconcileIssueHead" \in Command
VARIABLES phase, tip, head, invalidated, actor, guards, moved
vars == <<phase, tip, head, invalidated, actor, guards, moved>>
\* Current version and intent, quiescent owner, PR identity, protection, ordered parents, fixed integration pin and ref.
Init == /\ phase = "Held" /\ tip = "Old" /\ head = "Old"
        /\ invalidated = FALSE /\ moved = FALSE
        /\ actor \in Actor /\ guards \in [1..6 -> BOOLEAN]
Next ==
    \/ /\ phase = "Held" /\ tip = "Old" /\ ~moved
       /\ actor = "Reconciler" /\ (\A k \in 1..6 : guards[k])
       /\ phase' = "Claimed" /\ UNCHANGED <<tip,head,invalidated,actor,guards,moved>>
    \/ /\ phase = "Claimed" /\ tip = "Old" /\ tip' = "Other"
       /\ UNCHANGED <<phase,head,invalidated,actor,guards,moved>>
    \/ /\ phase = "Claimed" /\ tip = "Old" /\ ~moved /\ tip' = "Both"
       /\ UNCHANGED <<phase,head,invalidated,actor,guards,moved>>
    \/ /\ phase = "Claimed" /\ tip = "Both"
       /\ phase' = "Confirmed" /\ head' = "Both" /\ invalidated' = TRUE
       /\ UNCHANGED <<tip,actor,guards,moved>>
    \/ /\ ~moved /\ moved' = TRUE /\ UNCHANGED <<phase,tip,head,invalidated,actor,guards>>
    \/ UNCHANGED vars
Safety == /\ ((head = "Both") <=> (phase = "Confirmed"))
          /\ ((phase = "Confirmed") => (tip = "Both" /\ invalidated))
          /\ ((tip = "Other") => head = "Old")
          /\ ((phase # "Held") => (actor = "Reconciler" /\ FALSE \notin {guards[k]:k \in 1..6}))
====================================================================

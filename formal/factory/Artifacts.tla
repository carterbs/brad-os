-------------------------- MODULE Artifacts --------------------------
EXTENDS Naturals, Sequences, Contract
ASSUME /\ "Submitted" \in Report /\ "Evidence" \in Receipt
       /\ "Verified" \in Phase /\ "Check" \in Kind
       /\ "Satisfied" \in Status /\ "Dot" \in Actor

\* One required private Check artifact in an evidence-only issue, two runs.
\* The bytes of each run are immutable once captured. Each read pairs the
\* requested run with a fresh scheduler snapshot. A fault models a mismatch
\* at read time, not a legal transition (e.g. an unrelated issue with a PR).
\* Foreman handles review externally. No release or merge effect.
Faults == {"issue","revision","head","run","task","pr","digest"}
Stages == {"Assigned","Captured","Submitted","Satisfied","Verified"}
VARIABLES stage, faults, answer, captured, generation, requested
vars == <<stage, faults, answer, captured, generation, requested>>
Init == /\ captured = FALSE /\ generation = 1 /\ requested \in 1..2
        /\ stage = "Assigned" /\ faults = {} /\ answer = "Unread"

Advance(old, new) ==
    /\ captured' = (captured \/ new = "Captured")
    /\ stage = old /\ stage' = new
    /\ faults = {} /\ answer' = "Unread"
    /\ UNCHANGED <<faults,generation,requested>>
\* Capture commits first. Crash/restart stutters at any durable boundary.
Progress == \/ Advance("Assigned","Captured")
            \/ Advance("Captured","Submitted")
            \/ Advance("Submitted","Satisfied")
            \/ Advance("Satisfied","Verified")
\* Authenticated Dot requests the current run. Project repair and successful
\* refill to a fresh assignment, leaving the original bytes private.
ContinueArtifact ==
    /\ stage = "Verified" /\ generation = 1 /\ faults = {}
    /\ generation' = 2 /\ captured' = FALSE /\ stage' = "Assigned"
    /\ answer' = "Unread" /\ UNCHANGED <<faults,requested>>
Invalidate ==
    /\ stage # "Assigned"
    /\ \E f \in Faults \ faults : faults' = faults \cup {f}
    /\ UNCHANGED <<stage,captured,generation,requested>> /\ answer' = "Unread"

Gates == <<stage = "Verified", "issue" \notin faults,
           "revision" \notin faults, "head" \notin faults,
           requested = generation /\ "run" \notin faults,
           stage \in {"Satisfied","Verified"} /\ "task" \notin faults,
           "pr" \notin faults, "digest" \notin faults>>
Read == /\ UNCHANGED <<stage,faults,captured,generation,requested>>
        /\ answer' = IF \A i \in DOMAIN Gates : Gates[i]
                     THEN "Available" ELSE "Hidden"
Next == Progress \/ ContinueArtifact \/ Invalidate \/ Read \/ UNCHANGED vars
Safety ==
    /\ (captured <=> stage # "Assigned")
    /\ stage \in Stages /\ faults \subseteq Faults
    /\ answer \in {"Unread","Available","Hidden"}
    /\ answer # "Unread" => ((answer = "Available") <=>
          (stage = "Verified" /\ requested = generation /\ faults = {}))
=====================================================================

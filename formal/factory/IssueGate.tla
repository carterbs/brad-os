------------------------- MODULE IssueGate -------------------------
EXTENDS Naturals, Contract
\* One approved issue, either one evidence-only task or one code task.
\* The adapter attests external facts. Each vector names a receipt trace
\* and its observable result. Reject means no committed transition.
Scenarios == {"VerifyOnly", "CheckFailed", "ClosedAtPr", "ClosedAtGate",
              "ClosedAtMerge", "GateFailed", "StaleBase", "MergeUnknown",
              "NoInclusion", "Included", "LateMerge"}
Disposition(s) ==
    CASE s = "VerifyOnly" -> "Verified"
      [] s \in {"CheckFailed", "GateFailed"} -> "Repair"
      [] s \in {"ClosedAtPr", "ClosedAtGate", "ClosedAtMerge"} -> "Blocked"
      [] s = "StaleBase" -> "Recheck"
      [] s = "MergeUnknown" -> "Merging"
      [] s = "Included" -> "Merged"
      [] s \in {"NoInclusion", "LateMerge"} -> "Reject"

VARIABLE decision
Init ==
    \/ \E s \in Scenarios : decision = <<s,1,1,1,1,1,Disposition(s)>>
    \/ \E base, ci, acceptance, protection, current \in 0..1 :
         decision = <<"Evidence", base, ci, acceptance, protection, current,
                      IF base + ci + acceptance + protection + current = 5
                      THEN "Merging" ELSE "Reject">>
Next == UNCHANGED decision
Safety ==
    /\ decision[7] \in Phase \cup {"Reject","Repair","Recheck"}
    /\ (decision[7] = "Merged") <=> (decision[1] = "Included")
    /\ (decision[7] = "Verified") <=> (decision[1] = "VerifyOnly")
    /\ decision[7] = "Merging" => \A j \in 2..6 : decision[j] = 1
=====================================================================

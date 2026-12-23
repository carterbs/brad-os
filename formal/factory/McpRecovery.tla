------------------------- MODULE McpRecovery -------------------------
EXTENDS Naturals, Contract
ASSUME "RecoverTask" \in Command
CONSTANTS ResetBudget, RequireBinding
\* One exhausted Code attempt, one free slot. The registered foreman has
\* independently checked readiness. TaskRecovery checks the admission inputs.
\* Binding at stop, receipt, blocker guidance, claims, successors, sends, retries.
VARIABLE view
bound == view[1]
mail == view[2]
mode == view[3]
claims == view[4]
runs == view[5]
sent == view[6]
budget == view[7]
Init == \E b \in 0..1 : view = <<b,"not_found","retry_once",0,0,0,2>>
Submit == /\ (~RequireBinding \/ bound = 1)
          /\ mail = "not_found" /\ mode = "retry_once"
          /\ view' = [view EXCEPT ![2] = "queued"]
LateBind == /\ bound = 0 /\ mail = "queued" /\ mode = "retry_once"
            /\ view' = [view EXCEPT ![3] = "inspect"]
\* An intervening Tick may invalidate the version without changing the
\* blocker. A contradictory launch binding also fences consumption.
Reject == /\ mail = "queued" /\ view' = [view EXCEPT ![2] = "rejected"]
Commit == /\ mail = "queued" /\ mode = "retry_once"
          /\ view' = <<bound,"applied","none",1,1,0,IF ResetBudget THEN 0 ELSE budget>>
Claim == /\ mail = "applied" /\ claims = 1 /\ sent = 0
         /\ view' = [view EXCEPT ![6] = 1]
Fail == /\ sent = 1 /\ claims = 1
        /\ view' = <<bound,mail,IF budget = 2 THEN "inspect" ELSE "backoff",0,runs,sent,budget>>
\* Identical replay and invalid submissions stutter.
Next == Submit \/ LateBind \/ Reject \/ Commit \/ Claim \/ Fail \/ UNCHANGED view
Consistent == (mail = "not_found" /\ mode = "retry_once") => ENABLED Submit
Safety == /\ sent <= runs /\ runs <= 1 /\ claims <= runs
          /\ (mail = "applied") <=> (runs = 1)
          /\ (sent = 1 /\ claims = 0) => (mode = "inspect" /\ budget = 2)
          /\ (mode = "retry_once") => (runs = 0)
======================================================================

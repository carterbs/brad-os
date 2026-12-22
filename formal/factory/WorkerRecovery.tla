------------------------- MODULE WorkerRecovery -------------------------
EXTENDS Naturals, Contract
CONSTANT Fault
Recovery == INSTANCE TaskRecovery WITH decision <- <<>>
Stages == Kind \cup Effect \cup ReleaseAction \cup {"Promotion"}
VARIABLES stage, problem, step, decision, redos, metric, notice, approval,
          worker, reran, gates, qa
vars == <<stage, problem, step, decision, redos, metric, notice, approval,
          worker, reran, gates, qa>>

\* The observation is trusted. Unknown publication is never proof of loss.
Init ==
    /\ stage \in Stages
    /\ problem \in ({"missing_prerequisite"} \cup
        CASE stage = "Merge" -> {"clean_advance", "conflict"}
          [] stage = "Promotion" -> {"promotion_conflict"}
          [] stage = "Publish" -> {"lost_unpublished", "unknown", "published"}
          [] OTHER -> {})
    /\ step = "observe" /\ decision = <<>> /\ approval = <<>>
    /\ redos = 0 /\ metric = 0 /\ notice = FALSE /\ worker = FALSE /\ reran = FALSE
    /\ gates = <<>> /\ qa = FALSE

Route(event, destination) ==
    /\ decision' = <<stage, event, destination>>
    /\ step' = destination
    /\ UNCHANGED <<stage, problem, approval, gates, qa>>

Observe ==
    /\ step = "observe"
    /\ CASE problem = "missing_prerequisite" -> Route(problem, "ask_foreman")
         [] problem = "clean_advance" -> Route(problem, "gate")
         [] problem \in {"conflict", "promotion_conflict"} -> Route(problem, "worker")
         [] problem = "lost_unpublished" -> Route(problem, "redo_and_notify")
         [] OTHER -> /\ step' = "reconcile"
                     /\ UNCHANGED <<decision, stage, problem, approval, gates, qa>>
    /\ redos' = IF step' = "redo_and_notify" THEN 1 ELSE 0
    /\ metric' = redos'
    /\ notice' = (redos' = 1 /\ Fault # "silent")
    /\ UNCHANGED <<worker, reran>>

\* The same missing candidate on the successor must not start a retry loop.
LoseAgain ==
    /\ step = "redo_and_notify"
    /\ Route("repeated_loss", "foreman")
    /\ UNCHANGED <<redos, metric, notice, worker, reran>>

\* Only the assigned worker may resolve a conflict. A repair changes the
\* candidate, and the worker cannot override incompatible product intent.
Resolve(actor) ==
    /\ step = "worker"
    /\ actor = "Worker"
    /\ worker' = (actor = "Worker")
    /\ \/ /\ Route("incompatible", "foreman") /\ reran' = FALSE
       \/ /\ step' = "gate" /\ reran' = TRUE
          /\ UNCHANGED <<decision, stage, problem, approval, gates, qa>>
    /\ UNCHANGED <<redos, metric, notice>>

\* Project a stopped, current attempt onto the same decision function
\* that TaskRecovery checks against the scheduler for all bindings.
Expand(actor, fresh, owner) ==
    /\ step = "ask_foreman"
    /\ (Recovery!Result(actor,"Stopped",fresh,TRUE,TRUE,TRUE,TRUE,TRUE,owner) = "Replan"
        \/ (Fault = "scope" /\ actor = "Dot" /\ fresh /\ ~owner))
    /\ approval' = <<actor, fresh, owner>>
    /\ step' = "replan"
    /\ UNCHANGED <<stage, problem, decision, redos, metric, notice, worker, reran, gates, qa>>

\* Refresh hosted evidence for an unchanged issue head without new worker QA.
\* A repaired promotion needs independent exact-head candidate QA as well.
Inspect(head, base, protected, ci, review, mergeable, candidateQA) ==
    /\ step = "gate"
    /\ LET pass == head /\ base /\ protected /\ ci /\ review /\ mergeable
       IN /\ gates' = <<head, base, protected, ci, review, mergeable, pass>>
          /\ step' = IF pass /\ (stage # "Promotion" \/ candidateQA \/ Fault = "stale")
                      THEN "merged" ELSE "hold"
    /\ qa' = candidateQA
    /\ UNCHANGED <<stage, problem, decision, redos, metric, notice, approval, worker, reran>>

Next ==
    \/ Observe \/ LoseAgain
    \/ \E a \in Actor : Resolve(a)
    \/ \E a \in Actor, f,o \in BOOLEAN : Expand(a,f,o)
    \/ \E h,b,p,c,r,m \in BOOLEAN, q \in (IF stage = "Promotion" THEN BOOLEAN ELSE {FALSE}) :
         Inspect(h,b,p,c,r,m,q)
    \/ UNCHANGED vars

Recorded == /\ redos = metric /\ ((redos = 1) <=> notice)
            /\ (step # "observe" /\ problem = "lost_unpublished") <=> (redos = 1)
            /\ problem \in {"unknown","published"} => step \in {"observe","reconcile"}
Authorized == step = "replan" => approval = <<"Dot", TRUE, TRUE>>
Protected == /\ (step = "merged" => /\ \A j \in 1..6 : gates[j]
                                      /\ stage = "Promotion" => qa)
             /\ problem = "clean_advance" => ~worker /\ ~reran
             /\ problem \in {"conflict","promotion_conflict"} /\ step \in {"gate","hold","merged"}
                  => worker /\ reran
             /\ decision # <<>> /\ decision[2] \in {"incompatible", "repeated_loss"}
                  => step = "foreman"
Spec == Init /\ [][Next]_vars /\ WF_vars(Observe)
Dispatched == <>(step # "observe")
============================================================================

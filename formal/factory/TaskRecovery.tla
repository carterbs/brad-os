------------------------ MODULE TaskRecovery ------------------------
EXTENDS Naturals, Contract
ASSUME "RecoverTask" \in Command
VARIABLE decision
\* One request on a specific prior run. The principal comes from the
\* launcher. Authorization for a changed intent is an independent input.
Result(actor,phase,fresh,exact,blocked,bound,clear,revision,approved) ==
    IF actor # "Dot" \/ phase # "Stopped" \/ ~fresh \/ ~exact \/ ~blocked
        \/ ~bound \/ ~clear THEN "Reject"
    ELSE IF ~revision THEN "Resume"
    ELSE IF approved THEN "Replan" ELSE "Reject"
\* Retry vectors use b for exact exhaustion, t for bound vs never started,
\* r for an already spent recovery and d for independent readiness evidence.
Retry(a,p,v,k,b,t,c,r,d) ==
    IF a = "Dot" /\ p = "Stopped" /\ v /\ k /\ b /\ c /\ ~r /\ d
    THEN "RetryOnce" ELSE "Reject"
Init ==
    \E a \in Actor, p \in RunPhase, v,k,b,t,c,r,d,x \in BOOLEAN :
        decision = <<a,p,v,k,b,t,c,r,d,x,IF x THEN Retry(a,p,v,k,b,t,c,r,d)
                                          ELSE Result(a,p,v,k,b,t,c,r,d)>>
Next == UNCHANGED decision
Safety ==
    LET ok == /\ decision[1] = "Dot" /\ decision[2] = "Stopped"
              /\ decision[3] /\ decision[4] /\ decision[5] /\ decision[7]
        ordinary == ok /\ decision[6] /\ ~decision[10]
        answer == decision[11]
    IN /\ (answer = "Resume") <=> (ordinary /\ ~decision[8])
       /\ (answer = "Replan") <=> (ordinary /\ decision[8] /\ decision[9])
       /\ (answer = "RetryOnce") <=> (ok /\ decision[10] /\ ~decision[8] /\ decision[9])
       /\ answer \in {"Resume","Replan","RetryOnce","Reject"}
=====================================================================

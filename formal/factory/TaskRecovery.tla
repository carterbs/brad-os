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
Init ==
    \E a \in Actor, p \in RunPhase, v,k,b,t,c,r,d \in BOOLEAN :
        decision = <<a,p,v,k,b,t,c,r,d,Result(a,p,v,k,b,t,c,r,d)>>
Next == UNCHANGED decision
Safety ==
    LET ok == /\ decision[1] = "Dot" /\ decision[2] = "Stopped"
              /\ \A j \in 3..7: decision[j]
        answer == decision[10]
    IN /\ (answer = "Resume") <=> (ok /\ ~decision[8])
       /\ (answer = "Replan") <=> (ok /\ decision[8] /\ decision[9])
       /\ answer \in {"Resume","Replan","Reject"}
=====================================================================

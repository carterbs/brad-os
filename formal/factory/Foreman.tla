-------------------------- MODULE Foreman ---------------------------
EXTENDS Naturals, Contract
\* One inert proposal. The port supplies the principal. Dot is trusted to
\* interpret conversation, never a worker or a string claiming to be Dot.
\* A prior adoption may consume this reference or link this proposal.
VARIABLE decision
Accept(actor,current,exists,intact,spent,linked) ==
    actor = "Dot" /\ current /\ exists /\ intact /\ ~spent /\ ~linked
Init ==
    \E actor \in Actor, current,exists,intact,spent,linked \in BOOLEAN :
        decision = <<actor,current,exists,intact,spent,linked,
                     Accept(actor,current,exists,intact,spent,linked)>>
Next == UNCHANGED decision
Safety ==
    LET refused == decision[1] \in {"Worker","Provider","Reconciler"}
                   \/ ~decision[2] \/ ~decision[3] \/ ~decision[4]
                   \/ decision[5] \/ decision[6]
    IN decision[7] = ~refused
====================================================================

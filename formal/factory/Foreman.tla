-------------------------- MODULE Foreman ---------------------------
EXTENDS Naturals, Contract
\* Dot is trusted to interpret the owner's conversation. Workers cannot
\* create approvals or rejection decisions by naming themselves.
VARIABLE decision
Operations == {"Accept", "Reject", "Amend", "Revise"}
Sources == {"Proposal", "Chat"}
Accept(actor,current,source,exists,intact,spent,linked,rejected) ==
    actor = "Dot" /\ current /\ source = "Proposal" /\ exists /\ intact
    /\ ~spent /\ ~linked /\ ~rejected
Reject(actor,current,source,exists,intact,spent,linked,rejected) ==
    actor = "Dot" /\ current /\ intact /\ ~spent /\ ~linked /\ ~rejected
    \* Chat rejection is pre-submission; Proposal requires the exact stored proposal.
    /\ (source = "Chat" \/ (source = "Proposal" /\ exists))
Amend(actor,current,intact,spent,rejected) ==
    actor = "Dot" /\ current /\ intact /\ ~spent /\ ~rejected
Revise(actor,current,source,exists,intact,spent,linked,rejected) ==
    actor = "Dot" /\ current /\ source = "Proposal" /\ exists /\ intact
    /\ ~spent /\ ~linked /\ ~rejected
Init ==
    \E operation \in Operations, actor \in Actor, source \in Sources,
       current,exists,intact,spent,linked,rejected \in BOOLEAN :
        decision = <<operation,actor,current,source,exists,intact,spent,
                     linked,rejected,
                     CASE operation = "Accept" ->
                            Accept(actor,current,source,exists,intact,spent,linked,rejected)
                       [] operation = "Reject" ->
                            Reject(actor,current,source,exists,intact,spent,linked,rejected)
                       [] operation = "Amend" ->
                            Amend(actor,current,intact,spent,rejected)
                       [] operation = "Revise" ->
                            Revise(actor,current,source,exists,intact,spent,linked,rejected)>>
Next == UNCHANGED decision
Safety ==
    LET expected ==
        CASE decision[1] = "Accept" ->
               Accept(decision[2],decision[3],decision[4],decision[5],
                      decision[6],decision[7],decision[8],decision[9])
          [] decision[1] = "Reject" ->
               Reject(decision[2],decision[3],decision[4],decision[5],
                      decision[6],decision[7],decision[8],decision[9])
          [] decision[1] = "Amend" ->
               Amend(decision[2],decision[3],decision[6],decision[7],decision[9])
          [] decision[1] = "Revise" ->
               Revise(decision[2],decision[3],decision[4],decision[5],
                      decision[6],decision[7],decision[8],decision[9])
    IN decision[10] = expected
====================================================================

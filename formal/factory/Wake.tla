---------------------------- MODULE Wake ---------------------------
EXTENDS Naturals, Contract
\* Exhaust the read projection, including stale facts. Other represents
\* another actionable issue. Each approval belongs to an independent ID.
VARIABLE decision
Sources == {"None", "Standalone", "Pending", "Missing", "Linked"}
Wake(p,s,h,w,q,k,a,c,d,r,o) ==
    \/ q \/ o
    \/ /\ k \in {"Standalone","Pending"} /\ ~(a \/ c \/ d \/ r)
    \/ /\ p \notin {"Merged","Cancelled","Verified"}
       /\ h \/ p = "Blocked" \/ s = "Blocked" \/ (s = "Assigned" /\ w)
Init ==
    \E p \in Phase, s \in Status, k \in Sources,
       h,w,q,a,c,d,r,o \in BOOLEAN :
        decision = <<p,s,h,w,q,k,a,c,d,r,o,Wake(p,s,h,w,q,k,a,c,d,r,o)>>
Next == UNCHANGED decision
\* Independently enumerate the situations in which Dot can sleep.
Safety ==
    LET p == decision[1]
        s == decision[2]
        quiet == \/ p \in {"Verified","Cancelled","Merged"}
                 \/ /\ p \in {"Planning","Active","Candidate","Merging","Cancelling"}
                    /\ ~decision[3]
                    /\ (s \in {"Ready","Waiting","Checking","Integrating","Satisfied","Backoff"}
                       \/ (s = "Assigned" /\ ~decision[4]))
        handedOff == decision[6] \in {"None","Missing","Linked"}
                     \/ decision[7] \/ decision[8] \/ decision[9] \/ decision[10]
    IN (~decision[12]) <=> (quiet /\ handedOff /\ ~decision[5] /\ ~decision[11])
====================================================================

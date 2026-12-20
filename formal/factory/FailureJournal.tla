------------------------- MODULE FailureJournal -------------------------
EXTENDS Naturals, Sequences
CONSTANT Bug
\* A commit is atomic. detected is a ghost audit trail, never read by the
\* service. foreman reads one record per page and may disconnect and replay.
VARIABLES detected, journal, open, seen, connected, reboot
vars == <<detected,journal,open,seen,connected,reboot>>
Init == /\ detected = <<>> /\ journal = <<>> /\ seen = <<>>
        /\ open = FALSE /\ connected = TRUE /\ reboot = FALSE
Fail(kind) ==
    /\ Len(detected)<2
    /\ detected'=Append(detected,kind)
    /\ journal'=IF Bug="drop" THEN journal ELSE Append(journal,kind)
    /\ open'=TRUE /\ UNCHANGED <<connected,seen,reboot>>
Recover == /\ open /\ open'=FALSE
           /\ journal'=IF Bug="erase" THEN <<>> ELSE Append(journal,"recovered")
           /\ UNCHANGED <<detected,connected,seen,reboot>>
Restart == /\ reboot'= ~reboot
           /\ UNCHANGED <<detected,journal,open,seen,connected>>
Toggle == /\ connected'= ~connected
          /\ UNCHANGED <<detected,journal,open,seen,reboot>>
Read == /\ connected /\ Len(seen)<Len(journal)
        /\ seen'=Append(seen,journal[Len(seen)+1])
        /\ UNCHANGED <<detected,journal,open,connected,reboot>>
Next == Restart \/ Toggle \/ Read \/ Recover \/ (\E f \in {"timeout","limit"}: Fail(f))
Spec == Init /\ [][Next]_vars /\ SF_vars(Read) /\ WF_vars(Toggle)
Inspectable == SelectSeq(journal,LAMBDA f:f # "recovered")=detected
NoSkippedRecord == seen=SubSeq(journal,1,Len(seen))
CatchUp == (Len(seen)<Len(journal)) ~> (seen=journal)
=======================================================================

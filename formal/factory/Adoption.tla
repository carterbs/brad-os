------------------------- MODULE Adoption -------------------------
EXTENDS Naturals, Contract
ASSUME /\ "Reconciler" \in Actor /\ "ReconcileIssueHead" \in Command
CONSTANT Recoverable
VARIABLES taskTip, issueTip, head, run, held, receipt, guards
vars == <<taskTip, issueTip, head, run, held, receipt, guards>>
\* Stable facts for this attempt: current assignment/version/intent, exclusive
\* ownership, pinned protected base, single parent, checked review and tests.
Init == /\ guards \in [1..5 -> BOOLEAN]
        /\ taskTip = "Old" /\ issueTip = "Old" /\ head = "Old"
        /\ run = "Running" /\ held = FALSE /\ receipt = FALSE
PushTask == /\ run = "Running" /\ taskTip = "Old"
            /\ taskTip' = "Child"
            /\ UNCHANGED <<issueTip,head,run,held,receipt,guards>>
PushIssue == /\ run = "Running" /\ taskTip = "Child" /\ issueTip = "Old"
             /\ issueTip' = "Child"
             /\ UNCHANGED <<taskTip,head,run,held,receipt,guards>>
Block == /\ run = "Running" /\ run' = "StoppedBlocked" /\ held' = TRUE
         /\ UNCHANGED <<taskTip,issueTip,head,receipt,guards>>
Move == /\ held /\ ~receipt
        /\ \/ /\ taskTip' = "Other" /\ UNCHANGED issueTip
           \/ /\ issueTip' = "Other" /\ UNCHANGED taskTip
        /\ UNCHANGED <<head,run,held,receipt,guards>>
Verified == /\ held /\ run = "StoppedBlocked" /\ taskTip = "Child"
            /\ issueTip = "Child" /\ (\A k \in 1..5 : guards[k])
Adopt == /\ Recoverable /\ Verified /\ ~receipt
         /\ receipt' = TRUE /\ head' = "Child"
         /\ UNCHANGED <<taskTip,issueTip,run,held,guards>>
Next == PushTask \/ PushIssue \/ Block \/ Move \/ Adopt
Spec == Init /\ [][Next]_vars /\ WF_vars(Adopt)
Safety == /\ (receipt <=> head = "Child") /\ (receipt => Verified)
Progress == (Verified /\ ~receipt) ~> (receipt \/ ~Verified)
====================================================================

-------------------------- MODULE CodexRead --------------------------
EXTENDS Naturals
\* Finite thread/read projection. Inputs include inconsistent combinations.
VARIABLE observation
Identities == {"Match", "WrongThread", "WrongTurn", "Duplicate", "Superseded"}
Threads == {"Idle", "Running", "Approval", "Input", "Unloaded", "SystemError"}
Turns == {"Completed", "InProgress", "Interrupted", "Failed"}
Answers == {"Submit", "Block", "Malformed", "Commentary", "Missing", "Conflict"}

Classify(id, thread, turn, error, full, answer) ==
    CASE id # "Match" \/ error -> "Uncertain"
      [] OTHER -> IF turn = "InProgress"
                  THEN CASE thread = "Running" -> "Running"
                         [] thread \in {"Approval", "Input"} -> "Attention"
                         [] OTHER -> "Uncertain"
                  ELSE IF turn = "Completed" /\ thread = "Idle" /\ full
                       THEN CASE answer = "Submit" -> "Submitted"
                              [] answer = "Block" -> "Blocked"
                              [] OTHER -> "Uncertain"
                       ELSE "Uncertain"

Init ==
    \E id \in Identities, thread \in Threads, turn \in Turns,
       error \in BOOLEAN, full \in BOOLEAN, answer \in Answers :
        observation = <<id, thread, turn, error, full, answer,
                         Classify(id, thread, turn, error, full, answer)>>
Next == UNCHANGED observation

TerminalEvidence ==
    LET o == observation IN
    o[7] \in {"Submitted", "Blocked"} <=>
        (o[1] = "Match" /\ o[2] = "Idle" /\ o[3] = "Completed" /\
         ~o[4] /\ o[5] /\ o[6] \in {"Submit", "Block"})
=========================================================================

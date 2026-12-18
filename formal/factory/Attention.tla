-------------------------- MODULE Attention --------------------------
EXTENDS Naturals, Sequences, Contract
ASSUME "Attention" \in Command
\* Begin with one bound running attempt, either the first or a retry.
\* Each input is applied both with and without an existing wait.
Actions == {"Wait", "Clear", "Stop", "Reboot", "Cancel", "Unknown",
            "DuplicateStart", "StaleWait", "StaleClear", "WorkerWait"}
Outcome(w, a) ==
    LET reject == a \in {"StaleWait", "StaleClear", "WorkerWait"}
        after == IF reject \/ a = "DuplicateStart" THEN w
                 ELSE IF a = "Wait" THEN 1 ELSE 0
        change == IF w = after THEN "None"
                  ELSE IF after = 1 THEN "Raised" ELSE "Cleared"
        phase == CASE a = "Stop" -> "Stopped"
                   [] a \in {"Reboot", "Unknown"} -> "Unknown"
                   [] a = "Cancel" -> "Draining"
                   [] OTHER -> "Running"
    IN <<reject, after, change, phase, IF phase = "Stopped" THEN 0 ELSE 1>>

VARIABLE decision
Init ==
    \E generation \in 1..2, w \in 0..1, a \in Actions :
        decision = <<generation, w, a>> \o Outcome(w,a)
Next == UNCHANGED decision
Safety ==
    /\ decision[7] \in RunPhase
    /\ decision[5] = 1 => decision[7] = "Running"
    /\ decision[3] # "Stop" => decision[8] = 1
    /\ decision[4] => decision[2] = decision[5] /\ decision[6] = "None"
=====================================================================

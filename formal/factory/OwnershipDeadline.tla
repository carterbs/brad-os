------------------------- MODULE OwnershipDeadline -------------------------
EXTENDS Naturals, Contract
CONSTANT Limit, BreakDeadline
VARIABLES phase, age, occupied
v == <<phase, age, occupied>>
Init == /\ phase = "Unknown" /\ age = 0 /\ occupied = TRUE
\* A tick is a supervisor check after elapsed seconds. It may skip samples.
Clock == /\ phase = "Unknown" /\ age < Limit
         /\ age' \in (age+1)..Limit
         /\ phase' = IF age' = Limit /\ ~BreakDeadline THEN "Escalated" ELSE "Unknown"
         /\ UNCHANGED occupied
\* Notifications, timeouts, restarts and partial reads cannot reset the clock.
Uncertain == UNCHANGED v
RunningAgain == /\ phase \in {"Unknown","Escalated"}
                /\ phase' = "Running" /\ age' = 0 /\ UNCHANGED occupied
LoseContact == /\ phase = "Running" /\ phase' = "Unknown" /\ age' = 0 /\ UNCHANGED occupied
ConfirmedStop == /\ occupied /\ phase' = "Stopped" /\ occupied' = FALSE /\ age' = 0
Next == Clock \/ Uncertain \/ RunningAgain \/ LoseContact \/ ConfirmedStop
Spec == Init /\ [][Next]_v /\ WF_v(Clock)
Ownership == /\ phase \in RunPhase /\ (occupied <=> phase # "Stopped")
             /\ (phase = "Escalated" => age = Limit)
Deadline == phase = "Unknown" => age < Limit
NoPermanentUnknown == (phase = "Unknown") ~> (phase # "Unknown")
============================================================================

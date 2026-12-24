--------------------------- MODULE FloorProgress ---------------------------
EXTENDS Naturals
CONSTANT Bug
\* A fixed cohort. A slot may be unreadable, but it must never prevent the
\* others from being reconciled. A shared outage may persist indefinitely.
\* A successful read represents an authoritative running or terminal result.
VARIABLES pending, broken, cursor, outage, missed, hung, waiting, pulse
vars == <<pending,broken,cursor,outage,missed,hung,waiting,pulse>>
Slots == 1..3
Init == /\ pending = Slots /\ broken \in SUBSET Slots /\ cursor = 1
        /\ outage \in BOOLEAN /\ missed = 0 /\ hung = FALSE
        /\ waiting = 0 /\ pulse = FALSE
\* Deadline buckets 0 fresh, 1 heartbeat stale, 2 watchdog expired.
\* The external supervisor and clock, unlike the executor, can still run.
Freeze == /\ ~hung /\ hung' = TRUE
          /\ UNCHANGED <<pending,broken,cursor,outage,missed,waiting,pulse>>
Clock == /\ hung /\ missed < 2 /\ missed' = missed+1
         /\ UNCHANGED <<pending,broken,cursor,outage,hung,waiting,pulse>>
Restart == /\ missed=2 /\ Bug # "freeze" /\ hung'=FALSE /\ missed'=0
           /\ UNCHANGED <<pending,broken,cursor,outage,waiting,pulse>>
Restore == /\ outage /\ outage'=FALSE
           /\ UNCHANGED <<pending,broken,cursor,missed,hung,waiting,pulse>>
Pass == /\ ~hung
        /\ pending'=IF outage \/ cursor \in broken THEN pending ELSE pending \ {cursor}
        /\ cursor'=IF outage THEN cursor ELSE (cursor % 3)+1
        /\ waiting'=IF pending'#pending \/ pending={} THEN 0
                     ELSE IF waiting=2 THEN 2 ELSE waiting+1
        /\ pulse'= ~pulse
        /\ UNCHANGED <<broken,outage,hung,missed>>
Next == Freeze \/ Clock \/ Restart \/ Pass \/ Restore
Spec == Init /\ [][Next]_vars /\ WF_vars(Clock) /\ WF_vars(Restart) /\ SF_vars(Pass)
\* Require an actual non-stuttering internal transition even when the
\* dependency never recovers. Restore never counts as an internal action.
NoDeadlock == ENABLED (Clock \/ Restart \/ Pass)
Alarm == (missed>=1 \/ waiting=2 \/ outage) /\ Bug # "green"
Visible == (missed>=1 \/ waiting=2 \/ outage) => Alarm
Preserve == broken \subseteq pending
Restartable == hung ~> ~hung
HealthyPeers == (~outage) ~> (pending=broken)
ProgressOrAlarm == (pending # {}) ~> (pending={} \/ Alarm)
=============================================================================

------------------------- MODULE WorkerPool -------------------------
EXTENDS Naturals
CONSTANT Coupled
\* Five independent eligible issues. The first two agents may use both
\* guests indefinitely. This must never prevent the others from starting.
VARIABLES started, testing, clock
vars == <<started, testing, clock>>
Init == /\ started = 0 /\ testing = 0 /\ clock = FALSE
Tick == /\ clock' = ~clock
        /\ started' = IF started < (IF Coupled THEN 2 ELSE 5)
                      THEN started + 1 ELSE started
        /\ testing' \in 0..(IF started < 2 THEN started ELSE 2)
Spec == Init /\ [][Tick]_vars /\ WF_vars(Tick)
Safe == testing <= 2 /\ testing <= started /\ started <= 5
Full == <>(started = 5)
=====================================================================

-------------------------- MODULE RefillProgress --------------------------
EXTENDS Naturals
CONSTANT Bug, Delay
\* A rolling cohort. On receipt the next independent, approved, compatible
\* issue is already in the backlog. The current item may need a clean refresh.
\* A slow peer may occupy one of two guests forever. A separate uncertain
\* publication stays fenced. No new operator input or recovery list exists.
VARIABLES peer, step, waited, retry, moved, fresh, written, gap, parity, pulse
vars == <<peer, step, waited, retry, moved, fresh, written, gap, parity, pulse>>
Init == /\ peer \in BOOLEAN /\ step = "Scan" /\ waited = 0
        /\ retry = FALSE /\ moved = FALSE /\ fresh = FALSE /\ written = FALSE /\ gap = 0
        /\ parity = FALSE /\ pulse = FALSE

\* Abstract response budgets. The environment can delay any individual
\* request independently. Successful QA and CI are conditional on a viable
\* candidate. One transient worker failure and one competing protected
\* merge per issue may occur at the worst possible times.
External == {"Refs","Worker","Publish","CI","Merge","Refresh","Confirm"}
Internal == {"Scan","Dispatch","Backoff"}
\* At most two full worker-to-merge paths plus one failed worker.
\* Refs, two times (worker, publish, CI, merge), refresh, failed worker,
\* confirmation = 12 responses. Scan, three dispatches, backoff = 5 ticks.
Budget == 5 + 12 * (Delay + 1)
Change(p) == /\ step' = p /\ waited' = 0
Same == UNCHANGED <<retry, moved, fresh, written>>
Wait == /\ step \in External /\ waited < Delay /\ waited' = waited + 1
        /\ UNCHANGED step /\ Same
Factory ==
    \/ /\ step = "Scan" /\ Same
       /\ Change(IF Bug = "Serial" /\ peer THEN "Scan" ELSE "Refs")
    \/ /\ step = "Refs" /\ Change("Dispatch") /\ Same
    \/ /\ step = "Dispatch" /\ Change("Worker") /\ Same
    \/ /\ step = "Worker" /\ UNCHANGED <<moved, written>>
       /\ \/ /\ Change("Publish") /\ fresh' = TRUE /\ UNCHANGED retry
          \/ /\ ~retry /\ Change("Backoff") /\ retry' = TRUE /\ fresh' = FALSE
    \/ /\ step = "Backoff" /\ Change("Dispatch") /\ Same
    \/ /\ step = "Publish" /\ Change("CI") /\ Same
    \/ /\ step = "CI" /\ Change("Merge") /\ Same
    \/ /\ step = "Merge"
       /\ \/ /\ fresh /\ Change("Confirm") /\ written' = TRUE
             /\ UNCHANGED <<retry, moved, fresh>>
          \/ /\ ~moved /\ Change("Refresh") /\ moved' = TRUE /\ fresh' = FALSE
             /\ UNCHANGED <<retry, written>>
    \/ /\ step = "Refresh" /\ Same
       /\ Change(IF Bug = "Strand" THEN "Refresh" ELSE "Dispatch")
    \* A remote merge can lose its response. Read back the authoritative
    \* receipt instead of reissuing the write. Only a receipt resets gap.
    \/ /\ step = "Confirm" /\ written
       /\ IF Bug = "Forget" THEN Change("Confirm") /\ Same
          ELSE Change("Scan") /\ retry' = FALSE /\ moved' = FALSE /\ fresh' = FALSE /\ written' = FALSE
Tick == /\ (Wait \/ Factory)
        /\ UNCHANGED peer /\ pulse' = ~pulse
        /\ IF written /\ written' = FALSE
           THEN gap' = 0 /\ parity' = ~parity
           ELSE gap' = (IF gap < Budget THEN gap+1 ELSE gap) /\ UNCHANGED parity
\* Only time is fair. A wedged scheduler can tick forever without merging.
Spec == Init /\ [][Tick]_vars /\ WF_vars(Tick)
Safe == /\ (written <=> step = "Confirm") /\ (written => fresh)
        /\ step \in External \cup Internal /\ ENABLED Tick
WithinBudget == gap < Budget
Sustained == ([]<>parity) /\ ([]<>(~parity))
=============================================================================

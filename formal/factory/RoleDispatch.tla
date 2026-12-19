------------------------ MODULE RoleDispatch ------------------------
EXTENDS Naturals, Sequences, Contract
CONSTANT Attempts
ForKind(k) ==
    CASE k = "Planning" -> "Planner"
      [] k \in {"Code", "Check"} -> "Worker"
      [] k = "Review" -> "Inspector"
      [] k = "Integration" -> "Integrator"

\* One task, one initial reservation and bounded retries. The launch log
\* records (generation, role) pairs. Epoch zero models an unrelated receipt.
VARIABLES decision, launches, stopped
vars == <<decision, launches, stopped>>
kind == decision[1]
generation == decision[2]
role == decision[3]

Init ==
    /\ \E k \in Kind : decision = <<k, 1, ForKind(k)>>
    /\ launches = <<>>
    /\ stopped = 0

\* No resend after the durable send marker, even without a response.
Send(g) ==
    /\ launches' = IF g = generation /\ Len(launches) < g
                   THEN Append(launches, <<g, role>>) ELSE launches
    /\ UNCHANGED <<decision, stopped>>

\* Only confirmed termination of the current generation permits retry.
Stop(g) ==
    /\ stopped' = IF g = generation /\ g = Len(launches) THEN g ELSE stopped
    /\ UNCHANGED <<decision, launches>>

Retry ==
    /\ generation = stopped /\ generation < Attempts
    /\ decision' = <<kind, generation + 1, ForKind(kind)>>
    /\ UNCHANGED <<launches, stopped>>

Next ==
    \/ \E g \in 0..Attempts : Send(g) \/ Stop(g)
    \/ Retry

Safety ==
    /\ kind \in Kind /\ role \in Role /\ role # "Foreman"
    /\ generation \in 1..Attempts
    /\ stopped <= Len(launches) /\ Len(launches) <= generation
    /\ generation <= stopped + 1
    /\ \A g \in 1..Len(launches) : launches[g] = <<g, role>>
=====================================================================

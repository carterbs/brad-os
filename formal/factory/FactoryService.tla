--------------------------- MODULE FactoryService ---------------------------
EXTENDS Naturals, Sequences, Contract
\* One accepted agreement, its planner turn and the first downstream reservation.
\* Mailboxes: 0 absent, 1 queued, 2 journal committed, 3 ack committed.
\* outcome: 0 none, 1 blocked, 2 validated one-task plan.
VARIABLES mail, sent, external, bound, started, outcome, result, recovering,
          claims, runs, rebooted, trace, projection
state == <<mail, sent, external, bound, started, outcome, result, recovering,
           claims, runs, rebooted>>
vars == <<state, trace, projection>>
Init ==
    /\ mail = 0 /\ sent = 0 /\ external = 0 /\ bound = 0 /\ started = 0
    /\ outcome = 0 /\ result = 0 /\ recovering = 0 /\ claims = 0 /\ runs = 0 /\ rebooted = 0
    /\ trace = <<>>
    /\ projection = state

\* The journal and outbox commit together. An interrupted acknowledgement
\* repeats the same inbox identity, never the transition.
Enqueue == /\ mail = 0 /\ mail' = 1
           /\ UNCHANGED <<sent, external, bound, started, outcome, result,
                          recovering, claims, runs, rebooted>>
Commit == /\ mail = 1 /\ mail' = 2 /\ claims' = 1 /\ runs' = 1
          /\ UNCHANGED <<sent, external, bound, started, outcome, result, recovering, rebooted>>
Ack == /\ mail = 2 /\ mail' = 3
       /\ UNCHANGED <<sent, external, bound, started, outcome, result, recovering, claims, runs, rebooted>>
Claim == /\ mail = 3 /\ sent = 0 /\ sent' = 1
         /\ UNCHANGED <<mail, external, bound, started, outcome, result, recovering, claims, runs, rebooted>>
Launch == /\ sent = 1 /\ external = 0 /\ recovering = 0 /\ external' = external + 1
          /\ UNCHANGED <<mail, sent, bound, started, outcome, result, recovering, claims, runs, rebooted>>
Bind == /\ external = 1 /\ bound = 0 /\ recovering = 0 /\ bound' = 1
        /\ UNCHANGED <<mail, sent, external, started, outcome, result, recovering, claims, runs, rebooted>>
Start == /\ bound = 1 /\ started = 0 /\ started' = 1 /\ recovering' = 0
         /\ UNCHANGED <<mail, sent, external, bound, outcome, result, claims, runs, rebooted>>
\* A matching authoritative stopped observation can arrive after recovery.
Finish(n) == /\ started = 1 /\ outcome = 0 /\ outcome' = n /\ result' = 1
             /\ UNCHANGED <<mail, sent, external, bound, started, recovering, claims, runs, rebooted>>
Settle == /\ claims' = IF outcome = 2 THEN 1 ELSE 0
          /\ runs' = IF outcome = 2 THEN 2 ELSE 1
          /\ recovering' = 0
Record == /\ result = 1 /\ result' = 2 /\ Settle
          /\ UNCHANGED <<mail, sent, external, bound, started, outcome, rebooted>>
AckResult == /\ result = 2 /\ result' = 3
             /\ UNCHANGED <<mail, sent, external, bound, started, outcome, recovering, claims, runs, rebooted>>
\* Reopen drains durable input before reconciling claimed launches. A lost
\* unbound send has no automatic recovery under this provider contract.
Reboot ==
    /\ rebooted = 0 /\ rebooted' = 1
    /\ mail' = IF mail > 0 THEN 3 ELSE 0
    /\ result' = IF result > 0 THEN 3 ELSE 0
    /\ IF result > 0 THEN Settle
       ELSE /\ claims' = IF mail > 0 THEN 1 ELSE 0
            /\ runs' = claims'
            /\ recovering' = sent
    /\ UNCHANGED <<sent, external, bound, started, outcome>>

Step(n) ==
    CASE n = 1 -> Enqueue [] n = 2 -> Commit [] n = 3 -> Ack
      [] n = 4 -> Claim [] n = 5 -> Launch [] n = 6 -> Bind
      [] n = 7 -> Start [] n = 8 -> Finish(1) [] n = 9 -> Finish(2)
      [] n = 10 -> Record [] n = 11 -> AckResult [] n = 12 -> Reboot
Next ==
    \/ \E n \in 1..12 : /\ Step(n) /\ trace' = Append(trace,n) /\ projection' = state'
    \/ UNCHANGED vars
\* Negative control only. Repeat an ambiguous remote launch on recovery.
UnsafeNext ==
    \/ Next
    \/ /\ recovering = 1 /\ bound = 0 /\ external = 1
       /\ external' = external + 1 /\ trace' = Append(trace,13)
       /\ UNCHANGED <<mail, sent, bound, started, outcome, result, recovering,
                       claims, runs, rebooted>>
       /\ projection' = state'
Safety ==
    /\ started <= bound /\ bound <= external /\ external <= sent /\ sent <= 1
    /\ claims \in 0..1 /\ runs \in 0..2
    /\ (sent = 1 => mail = 3)
    /\ (mail >= 2 /\ result < 2 => claims = 1 /\ runs = 1)
    /\ (result > 0 => started = 1)
    /\ (result >= 2 => recovering = 0 /\ runs = outcome /\ claims = outcome - 1)
    /\ (recovering = 1 => sent = 1 /\ claims = 1)
    /\ (runs = 2 => outcome = 2 /\ result >= 2)
=============================================================================

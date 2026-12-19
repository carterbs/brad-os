------------------------------ MODULE Queue ------------------------------
EXTENDS Naturals

\* B depends on A in the first issue. C is an independent second issue.
\* Up to two attempts per task and a shared pool of zero, one or two slots.
CONSTANTS Capacity, Blind
ASSUME Capacity \in 0..2 /\ Blind \in BOOLEAN
Tasks == {"A", "B", "C"}
Issues == 1..2
Issue(t) == IF t = "C" THEN 2 ELSE 1
Slots == 1..Capacity

\* Pending is the committed launch outbox. Sent persists before external I/O.
\* A lost response stays Sent until the provider can prove ownership or exit.
VARIABLES offline, approval, phase, generation, prerequisite, slot, provider
vars == <<offline, approval, phase, generation, prerequisite, slot, provider>>
Enabled(t) == approval[Issue(t)] = "Planned"

Init ==
    /\ offline = FALSE
    /\ approval = [i \in Issues |-> "Absent"]
    /\ phase = [t \in Tasks |-> "Waiting"]
    /\ generation = [t \in Tasks |-> 0]
    /\ prerequisite = 0
    /\ slot = [t \in Tasks |-> 0]
    /\ provider = [t \in Tasks |-> "None"]

CrashOrRestart ==
    /\ offline' = ~offline
    /\ UNCHANGED <<approval, phase, generation, prerequisite, slot, provider>>

Advance(i) ==
    /\ approval[i] # "Cancelled"
    /\ approval' = [approval EXCEPT ![i] =
                       CASE @ = "Absent" -> "Agreed"
                         [] @ = "Agreed" -> "Planned"
                         [] OTHER -> "Cancelled"]
    /\ UNCHANGED <<offline, phase, generation, prerequisite, slot, provider>>

Reserve(t) ==
    /\ phase[t] = "Waiting" /\ Enabled(t) /\ generation[t] < 2
    /\ t # "B" \/ phase["A"] = "Done"
    /\ \E s \in Slots :
          /\ \A u \in Tasks : slot[u] # s
          /\ slot' = [slot EXCEPT ![t] = s]
    /\ phase' = [phase EXCEPT ![t] = "Pending"]
    /\ generation' = [generation EXCEPT ![t] = @ + 1]
    /\ prerequisite' = IF t = "B" THEN generation["A"] ELSE prerequisite
    /\ UNCHANGED <<offline, approval, provider>>

\* Cancellation can retract pending work. Sent operations must drain.
SendOrRetract(t) ==
    /\ phase[t] = "Pending"
    /\ phase' = [phase EXCEPT ![t] = IF Enabled(t) THEN "Sent" ELSE "Waiting"]
    /\ slot' = IF Enabled(t) THEN slot ELSE [slot EXCEPT ![t] = 0]
    /\ UNCHANGED <<offline, approval, generation, prerequisite, provider>>

\* Remote starts and exits can occur while the writer is down.
Remote(t) ==
    /\ \/ /\ phase[t] = "Sent" /\ provider[t] = "None"
          /\ provider' = [provider EXCEPT ![t] = "Running"]
       \/ /\ provider[t] = "Running"
          /\ provider' = [provider EXCEPT ![t] = "Exited"]
    /\ UNCHANGED <<offline, approval, phase, generation, prerequisite, slot>>

LookupOrBlindResend(t) ==
    /\ phase[t] = "Sent" /\ provider[t] = "Running"
    /\ \/ /\ phase' = [phase EXCEPT ![t] = "Confirmed"]
          /\ UNCHANGED provider
       \/ /\ Blind
          /\ provider' = [provider EXCEPT ![t] = "Duplicate"]
          /\ UNCHANGED phase
    /\ UNCHANGED <<offline, approval, generation, prerequisite, slot>>

\* Receive after arbitrary delay. Stale and duplicate receipts stutter.
Receive(t, g, success) ==
    IF g = generation[t] /\ provider[t] = "Exited"
    THEN /\ phase' = [phase EXCEPT ![t] =
                         IF success /\ Enabled(t) THEN "Done" ELSE "Waiting"]
         /\ slot' = [slot EXCEPT ![t] = 0]
         /\ provider' = [provider EXCEPT ![t] = "None"]
         /\ UNCHANGED <<offline, approval, generation, prerequisite>>
    ELSE UNCHANGED vars

Next ==
    \/ CrashOrRestart
    \/ \E t \in Tasks : Remote(t)
    \/ /\ ~offline
       /\ \/ \E i \in Issues : Advance(i)
          \/ \E t \in Tasks :
                 \/ Reserve(t)
                 \/ SendOrRetract(t)
                 \/ LookupOrBlindResend(t)
                 \/ \E g \in 1..generation[t], ok \in BOOLEAN : Receive(t, g, ok)
    \/ UNCHANGED vars

Safety ==
    /\ \A t \in Tasks :
         /\ generation[t] \in 0..2
         /\ slot[t] \in 0..Capacity
         /\ (slot[t] # 0) <=> (phase[t] \in {"Pending", "Sent", "Confirmed"})
         /\ \A u \in Tasks \ {t} : slot[t] = 0 \/ slot[t] # slot[u]
         /\ provider[t] # "None" => phase[t] \in {"Sent", "Confirmed"}
         /\ generation[t] > 0 => approval[Issue(t)] \in {"Planned", "Cancelled"}
    /\ generation["B"] > 0 =>
           (phase["A"] = "Done" /\ prerequisite = generation["A"])

OneWorker == \A t \in Tasks : provider[t] # "Duplicate"
=============================================================================

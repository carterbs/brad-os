-------------------- MODULE MacSlots --------------------
EXTENDS Naturals, FiniteSets
CONSTANT Strict
Workers == 1..5
Slots == 1..2
VARIABLES active, held, dirty
vars == <<active, held, dirty>>
Init == /\ active = Workers
        /\ held = [s \in Slots |-> 0]
        /\ dirty = {}
Acquire(w,s) ==
    /\ w \in active /\ held[s] = 0
    /\ \A t \in Slots : held[t] # w
    /\ ~Strict \/ s \notin dirty
    /\ held' = [held EXCEPT ![s] = w]
    /\ UNCHANGED <<active,dirty>>
Release(s) ==
    /\ held[s] # 0
    /\ held' = [held EXCEPT ![s] = 0]
    /\ dirty' = dirty \cup {s}
    /\ UNCHANGED active
Cancel(w) ==
    /\ w \in active
    /\ active' = active \ {w}
    /\ held' = [s \in Slots |-> IF held[s] = w THEN 0 ELSE held[s]]
    /\ dirty' = dirty \cup {s \in Slots : held[s] = w}
Cleanup(s) ==
    /\ s \in dirty /\ held[s] = 0
    /\ dirty' = dirty \ {s}
    /\ UNCHANGED <<active,held>>
Restart ==
    /\ dirty' = dirty \cup {s \in Slots : held[s] # 0}
    /\ held' = [s \in Slots |-> 0]
    /\ active' = {}
Next == \/ \E w \in Workers, s \in Slots : Acquire(w,s)
        \/ \E s \in Slots : Release(s) \/ Cleanup(s)
        \/ \E w \in Workers : Cancel(w)
        \/ Restart
Safety == /\ \A s \in Slots : held[s] = 0 \/ (held[s] \in active /\ s \notin dirty)
          /\ held[1] = 0 \/ held[1] # held[2]
=========================================================

-------------------- MODULE WorkerQA --------------------
EXTENDS Naturals, FiniteSets
CONSTANT Strict
VARIABLES lease, tested, tip, frozen, evidence, promoted
vars == <<lease, tested, tip, frozen, evidence, promoted>>
Workers == {1, 2}
Init == /\ lease = [w \in Workers |-> 0]
        /\ tested = {}
        /\ tip = 0 /\ frozen = 0 /\ evidence = {} /\ promoted = 0
Acquire(w,d) ==
    /\ lease[w] = 0 /\ w \notin tested
    /\ \A other \in Workers : lease[other] # d
    /\ lease' = [lease EXCEPT ![w] = d]
    /\ UNCHANGED <<tested, tip, frozen, evidence, promoted>>
Finish(w) ==
    /\ lease[w] # 0
    /\ tested' = tested \cup {w}
    /\ lease' = [lease EXCEPT ![w] = 0]
    /\ UNCHANGED <<tip, frozen, evidence, promoted>>
Merge ==
    /\ tip < Cardinality(tested)
    /\ tip' = tip + 1
    /\ UNCHANGED <<lease, tested, frozen, evidence, promoted>>
Freeze ==
    /\ tip > frozen /\ frozen' = tip /\ evidence' = {}
    /\ UNCHANGED <<lease, tested, tip, promoted>>
Observe(k) ==
    /\ frozen > 0 /\ evidence' = evidence \cup {k}
    /\ UNCHANGED <<lease, tested, tip, frozen, promoted>>
Promote ==
    /\ frozen > 0 /\ evidence = {"intent","integration","exploration"}
    /\ (~Strict \/ frozen = tip)
    /\ promoted' = tip
    /\ UNCHANGED <<lease, tested, tip, frozen, evidence>>
Next == \/ \E w,d \in Workers : Acquire(w,d)
        \/ \E w \in Workers : Finish(w)
        \/ Merge \/ Freeze \/ Promote
        \/ \E k \in {"intent","integration","exploration"} : Observe(k)
Safety == /\ lease[1] = 0 \/ lease[1] # lease[2]
          /\ promoted <= frozen /\ frozen <= tip /\ tip <= Cardinality(tested)
=========================================================

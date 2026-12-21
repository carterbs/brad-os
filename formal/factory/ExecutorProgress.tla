----------------------- MODULE ExecutorProgress -----------------------
EXTENDS Naturals, FiniteSets
CONSTANT Bug
\* A finite cohort of two approved, independent issues. Held work is outside the cohort.
\* After a crash one or both slots are dirty. A busy peer can occupy slot
\* two indefinitely. Tart eventually confirms at least one stopped clone,
\* and its deletion succeeds after at most one transient error. External
\* requests represent completed responses. One competing merge can occur
\* per issue between validation and acceptance. No fair merge assumption.
VARIABLES dirty, busy, transient, pending, item, step, moved, fresh, tick, decision
vars == <<dirty,busy,transient,pending,item,step,moved,fresh,tick,decision>>
Init == /\ dirty \in {{1},{1,2}} /\ busy = ({1,2} \ dirty)
        /\ transient \in BOOLEAN /\ pending = {1,2} /\ item = 0
        /\ step = "scan" /\ moved = FALSE /\ fresh = FALSE /\ tick = FALSE /\ decision = <<>>
Capacity == ({1,2} \ (dirty \cup busy)) # {}
Same == UNCHANGED <<item,pending,step,moved,fresh>>
Cleanup == /\ step = "scan" /\ pending # {} /\ ~Capacity
           /\ Same /\ decision' = <<>>
           /\ IF Bug = "Orphan" THEN UNCHANGED <<dirty,transient>>
              ELSE IF transient THEN transient' = FALSE /\ UNCHANGED dirty
              ELSE /\ \E d \in dirty : dirty' = dirty \ {d}
                   /\ UNCHANGED transient
Work == /\ UNCHANGED <<dirty, transient>>
        /\ CASE step = "scan" ->
              /\ Capacity /\ decision' = <<>>
              /\ IF pending = {} THEN Same
                 ELSE /\ item' \in pending /\ step' = "validate"
                      /\ UNCHANGED <<pending,moved,fresh>>
           [] step = "validate" ->
              /\ step' = "compare" /\ decision' = <<>>
              /\ UNCHANGED <<item,pending>>
              /\ \/ /\ fresh' = TRUE /\ UNCHANGED moved
                 \/ /\ ~moved /\ moved' = TRUE /\ fresh' = FALSE
           [] step = "compare" ->
              /\ UNCHANGED <<item,pending,fresh,moved>>
              /\ step' = IF fresh THEN "qa" ELSE IF Bug = "Stale" THEN "compare" ELSE "validate"
              /\ decision' = <<IF fresh THEN 0 ELSE 1, IF step' = "validate" THEN 1 ELSE 0>>
           [] step = "qa" ->
              /\ step' = "confirm" /\ decision' = <<>>
              /\ UNCHANGED <<item,pending,fresh,moved>>
           [] step = "confirm" ->
              /\ pending' = pending \ {item} /\ step' = "scan" /\ item' = 0
              /\ fresh' = FALSE /\ moved' = FALSE /\ decision' = <<>>
Next == /\ tick' = ~tick /\ UNCHANGED busy /\ (Cleanup \/ Work)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Safe == /\ item \in {0,1,2} /\ dirty \cap busy = {}
        /\ (step \in {"qa","confirm"} => fresh /\ Capacity /\ item \in pending)
        /\ ENABLED Next
Progress == \A i \in {1,2}: <>(i \notin pending)
=======================================================================

---------------------------- MODULE Admission ----------------------------
EXTENDS Naturals, Contract
ASSUME /\ "Capacity" \in Command /\ "Launch" \in Effect
       /\ "Dot" \in Actor /\ "Planning" \in Kind /\ "Ready" \in Status

\* Both issues waited with capacity held at zero. Issue 2 has the earlier
\* ready sequence, so it wins an effective-rank tie despite its larger ID.
VARIABLE decision
Rank(p, elapsed) == IF elapsed >= p THEN 0 ELSE p - elapsed
Choice(old, new, elapsed, global, local, exclusive) ==
    LET first == IF Rank(old,elapsed) <= new THEN 2 ELSE 1
    IN <<IF global = 0 \/ local = 0 THEN 0 ELSE first,
         IF global = 2 /\ local = 2 /\ exclusive = 0 THEN 3-first ELSE 0>>

Init ==
    \E old, new \in 0..3, elapsed \in 0..3,
       global, local \in 0..2, exclusive \in 0..1 :
        LET answer == Choice(old,new,elapsed,global,local,exclusive)
        IN decision = <<old,new,elapsed,global,local,exclusive,answer[1],answer[2]>>

Next == UNCHANGED decision
Safety ==
    /\ (decision[7] = 0) <=> (decision[4] = 0 \/ decision[5] = 0)
    /\ decision[8] # 0 =>
        /\ decision[7] # decision[8]
        /\ decision[4] = 2 /\ decision[5] = 2 /\ decision[6] = 0
=============================================================================

----------------------- MODULE GuestQueue -----------------------
EXTENDS Naturals
CONSTANT FairQueue
\* Track one request through successive guest releases. At most four
\* older workers can precede it. Each active guest eventually returns
\* or times out. New submissions may arrive after every release.
VARIABLES ahead, admitted, bypassed
vars == <<ahead, admitted, bypassed>>
Init == /\ ahead \in 0..4 /\ admitted = FALSE /\ bypassed = FALSE
Release == /\ ~admitted
           /\ admitted' = (ahead = 0)
           /\ ahead' = IF ahead > 0 THEN ahead - 1 ELSE 0
           /\ UNCHANGED bypassed
CancelOlder == /\ ahead > 0 /\ ahead' = ahead - 1
               /\ UNCHANGED <<admitted, bypassed>>
Overtake == /\ ~FairQueue /\ ~admitted /\ ahead = 0
            /\ bypassed' = TRUE /\ UNCHANGED <<ahead, admitted>>
Next == Release \/ CancelOlder \/ Overtake \/ (admitted /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Release \/ Overtake)
Ordered == ~bypassed
Progress == <>admitted
=================================================================

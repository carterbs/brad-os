--------------------------- MODULE CandidateQa ----------------------------
EXTENDS Naturals, FiniteSets

CONSTANT Fault

VARIABLES integration, observed, agedThrough, online, qualified,
          certified, active, intent, main, clearance

vars == <<integration, observed, agedThrough, online, qualified,
          certified, active, intent, main, clearance>>

\* Three feature merges with one maintenance commit between the first two.
\* Numeric positions stand for distinct first-parent commits. In this finite
\* model a revision is a new immutable candidate SHA and tree. A cap of two is
\* enough to reach both the batch boundary and a subsequent partial batch.
History == 1..4
Maintenance == 2
BatchCap == 2
Positions(first, last) == first..last
Features(first, last) == Positions(first, last) \ {Maintenance}
Criteria(first, last) ==
    {<<issue, 1>> : issue \in Features(first, last)}
    \cup (IF 1 \in Features(first, last) THEN {<<1, 2>>} ELSE {})

\* A protected main identity identifies the promoted prefix and candidate
\* revision. Actual Git readback also checks the previous main, parents and
\* the promoted tree. Those observations are trusted inputs to the model.
Baseline == <<0, 0>>
NoCase == [first |-> 0, last |-> 0, revision |-> 0, run |-> 0,
           accepted |-> {}, failed |-> {}, qa |-> <<0, 0, 0, 0>>,
           ci |-> Baseline, propagated |-> FALSE]
NoIntent == [previous |-> Baseline, candidate |-> NoCase]
CandidateId(c) == <<c.last, c.revision>>
QaIdentity(c) == <<c.first, c.last, c.revision, c.run>>
Cleared(c) ==
    /\ c.last > 0
    /\ c.qa = QaIdentity(c)
    /\ c.accepted = Criteria(c.first, c.last)
    /\ c.failed = {}
    /\ c.ci = CandidateId(c)
    /\ c.propagated
InFlight == active # NoCase
Open == online /\ InFlight /\ intent = NoIntent
Backlog == Features(certified[1] + 1, observed)
CapReached == Cardinality(Backlog) >= BatchCap
OldestExpired == \E feature \in Backlog : feature <= agedThrough

\* Cut at the Nth feature and leave subsequent commits in the backlog.
\* With a smaller batch after the deadline, carry its observed maintenance commits.
Cut ==
    IF CapReached
    THEN CHOOSE n \in Backlog : Cardinality(Features(certified[1] + 1, n)) = BatchCap
    ELSE observed

Init ==
    /\ integration = 0
    /\ observed = 0
    /\ agedThrough = 0
    /\ online = TRUE
    /\ qualified = FALSE
    /\ certified = Baseline
    /\ active = NoCase
    /\ intent = NoIntent
    /\ main = Baseline
    /\ clearance = {}

Qualify ==
    /\ online
    /\ ~qualified
    /\ qualified' = TRUE
    /\ UNCHANGED <<integration, observed, agedThrough, online,
                   certified, active, intent, main, clearance>>

Merge ==
    /\ integration < 4
    /\ integration' = integration + 1
    /\ UNCHANGED <<observed, agedThrough, online, qualified,
                   certified, active, intent, main, clearance>>

\* The trusted observer can extend its confirmed integration history by only
\* the next first parent, after independently identifying its obligation or
\* maintenance provenance.
Observe ==
    /\ online
    /\ observed < integration
    /\ observed' = observed + 1
    /\ UNCHANGED <<integration, agedThrough, online, qualified,
                   certified, active, intent, main, clearance>>

\* Abstract the observed clock by advancing the position through which the
\* ten-minute deadline has actually elapsed. The candidate currently in QA
\* cannot supply that deadline for newer merges.
Wait ==
    /\ agedThrough < observed
    /\ agedThrough' = agedThrough + 1
    /\ UNCHANGED <<integration, observed, online, qualified,
                   certified, active, intent, main, clearance>>

Freeze ==
    /\ online
    /\ qualified
    /\ ~InFlight
    /\ Backlog # {}
    /\ CapReached \/ OldestExpired
    /\ active' = [NoCase EXCEPT
                     !.first = certified[1] + (IF Fault = "skip-prefix" THEN 2 ELSE 1),
                     !.last = Cut,
                     !.propagated = TRUE]
    /\ UNCHANGED <<integration, observed, agedThrough, online, qualified,
                   certified, intent, main, clearance>>

\* QA can arrive out of order or from a replaced candidate or attempt. A
\* stale result makes no state change. Each recorded criterion represents a
\* validated host artifact and one independently submitted observation.
Report(identity, criterion, passed) ==
    /\ Open
    /\ identity = QaIdentity(active)
    /\ criterion \in Criteria(active.first, active.last)
    /\ criterion \notin active.accepted \cup active.failed
    /\ active' = IF passed
                  THEN [active EXCEPT !.accepted = @ \cup {criterion}, !.qa = identity]
                  ELSE [active EXCEPT !.failed = @ \cup {criterion}, !.qa = identity]
    /\ UNCHANGED <<integration, observed, agedThrough, online, qualified,
                   certified, intent, main, clearance>>

CheckCI(candidate) ==
    /\ Open
    /\ candidate = CandidateId(active)
    /\ active' = [active EXCEPT !.ci = candidate]
    /\ UNCHANGED <<integration, observed, agedThrough, online, qualified,
                   certified, intent, main, clearance>>

Retry ==
    /\ Open
    /\ active.run = 0
    /\ active.accepted # Criteria(active.first, active.last)
    /\ active.failed = {}
    /\ active' = [active EXCEPT !.run = 1, !.accepted = {}, !.qa = NoCase.qa]
    /\ UNCHANGED <<integration, observed, agedThrough, online, qualified,
                   certified, intent, main, clearance>>

\* Keep the candidate's integration prefix. Reset the proof of both QA and CI
\* when a repair changes the candidate tree. Retest and back-propagation can
\* finish in either order.
Repair ==
    /\ Open
    /\ active.revision = 0
    /\ active.failed # {}
    /\ active' = IF Fault = "stale-proof"
                 THEN [active EXCEPT !.revision = 1, !.run = 0, !.failed = {},
                                     !.ci = Baseline, !.propagated = FALSE]
                 ELSE [active EXCEPT !.revision = 1, !.run = 0, !.accepted = {},
                                     !.failed = {}, !.qa = NoCase.qa,
                                     !.ci = Baseline, !.propagated = FALSE]
    /\ UNCHANGED <<integration, observed, agedThrough, online, qualified,
                   certified, intent, main, clearance>>

Propagate ==
    /\ Open
    /\ active.revision = 1
    /\ active' = [active EXCEPT !.propagated = TRUE]
    /\ UNCHANGED <<integration, observed, agedThrough, online, qualified,
                   certified, intent, main, clearance>>

\* A durable intent is written before the guarded write to protected main.
\* The legacy release timer and worker processes cannot produce this intent.
Arm ==
    /\ Open
    /\ active.last > certified[1]
    /\ Cleared(active) \/ Fault = "unverified-promotion"
    /\ intent' = [previous |-> certified, candidate |-> active]
    /\ UNCHANGED <<integration, observed, agedThrough, online, qualified,
                   certified, active, main, clearance>>

\* The remote may commit after the coordinator goes offline. A duplicate
\* write has no effect because its expected predecessor has already moved.
WriteMain ==
    /\ intent # NoIntent
    /\ intent.previous = main
    /\ main' = CandidateId(intent.candidate)
    /\ UNCHANGED <<integration, observed, agedThrough, online, qualified,
                   certified, active, intent, clearance>>

\* Record clearance only after reading protected main back and matching the
\* persisted intent. A reply disconnected before this step is recovered by
\* observing that very same result.
Confirm ==
    /\ online
    /\ intent # NoIntent
    /\ main = CandidateId(intent.candidate)
    /\ certified' = main
    /\ clearance' = clearance \cup {intent}
    /\ active' = NoCase
    /\ intent' = NoIntent
    /\ UNCHANGED <<integration, observed, agedThrough, online, qualified, main>>

Crash ==
    /\ online
    /\ online' = FALSE
    /\ intent' = IF Fault = "lose-intent" THEN NoIntent ELSE intent
    /\ UNCHANGED <<integration, observed, agedThrough, qualified,
                   certified, active, main, clearance>>

Restart ==
    /\ ~online
    /\ online' = TRUE
    /\ UNCHANGED <<integration, observed, agedThrough, qualified,
                   certified, active, intent, main, clearance>>

Next ==
    \/ Qualify
    \/ Merge
    \/ Observe
    \/ Wait
    \/ Freeze
    \/ \E first, last \in History, rev, run \in 0..1,
          criterion \in Criteria(1, 4), passed \in BOOLEAN :
              Report(<<first, last, rev, run>>, criterion, passed)
    \/ \E last \in History, rev \in 0..1 : CheckCI(<<last, rev>>)
    \/ Retry
    \/ Repair
    \/ Propagate
    \/ Arm
    \/ WriteMain
    \/ Confirm
    \/ Crash
    \/ Restart

Spec == Init /\ [][Next]_vars

Ordered ==
    /\ certified[1] <= observed
    /\ observed <= integration
    /\ InFlight =>
         /\ active.first = certified[1] + 1
         /\ active.last \in active.first..observed
         /\ Cardinality(Features(active.first, active.last)) \in 1..BatchCap
    /\ \A p \in clearance :
         /\ p.candidate.first = p.previous[1] + 1
         /\ p.candidate.last > p.previous[1]
         /\ p.candidate.last <= certified[1]
    /\ \A position \in 1..certified[1] :
         \E p \in clearance :
             position \in Positions(p.candidate.first, p.candidate.last)

ExactEvidence ==
    /\ InFlight =>
         /\ active.accepted \cup active.failed \subseteq Criteria(active.first, active.last)
         /\ active.accepted \cap active.failed = {}
         /\ active.accepted \cup active.failed # {} => active.qa = QaIdentity(active)
         /\ active.ci = Baseline \/ active.ci = CandidateId(active)
    /\ \A p \in clearance : Cleared(p.candidate)

Protected ==
    /\ intent # NoIntent =>
         /\ qualified
         /\ intent.previous = certified
         /\ intent.candidate = active
         /\ Cleared(intent.candidate)
    /\ main # certified =>
         /\ intent # NoIntent
         /\ main = CandidateId(intent.candidate)
    /\ certified # Baseline =>
         \E p \in clearance : certified = CandidateId(p.candidate)
=============================================================================

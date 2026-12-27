---------------------- MODULE CandidateBatchProof ------------------------
EXTENDS Naturals, FiniteSets

CONSTANT Fault

VARIABLES guest, phase, nextCase, clean, history, accepted, defects, clearance

vars == <<guest, phase, nextCase, clean, history, accepted, defects, clearance>>

Guests == 1..2
Cases == 1..2
\* A case stands for one assigned issue. Its evidence is subdivided by
\* acceptance criterion. More than one criterion in a case lets TLC test an
\* incorrect reuse of evidence within an issue.
Criteria(i) == IF i = 1 THEN {<<1, 1>>, <<1, 2>>} ELSE {<<2, 1>>}
Required == UNION {Criteria(i) : i \in Cases}
NoArtifact == [pass |-> {}, failed |-> {}, isolated |-> FALSE, present |-> FALSE]

Init ==
    /\ guest = 0
    /\ phase = "idle"
    /\ nextCase = 1
    /\ clean = TRUE
    /\ history = [g \in Guests |-> [i \in Cases |-> NoArtifact]]
    /\ accepted = {}
    /\ defects = {}
    /\ clearance = FALSE

\* The guest number stands for a unique host-authorized run, broker binding,
\* and guest attempt on the exact candidate build. Keep old output available
\* to represent delayed replies. A new attempt clears prior accepted facts.
Begin ==
    /\ guest < 2 /\ ~clearance
    /\ guest' = guest + 1
    /\ phase' = "pending"
    /\ nextCase' = 1
    /\ clean' = TRUE
    /\ accepted' = {}
    /\ defects' = {}
    /\ UNCHANGED <<history, clearance>>

Reset ==
    /\ phase = "pending" /\ nextCase = 2 /\ ~clean
    /\ clean' = TRUE
    /\ UNCHANGED <<guest, phase, nextCase, history, accepted, defects, clearance>>

Case(passed, failed) ==
    /\ phase = "pending" /\ nextCase \in Cases
    /\ clean \/ Fault = "reuse-dirty-scenario"
    /\ passed \cup failed \subseteq Criteria(nextCase)
    /\ passed \cap failed = {}
    /\ history' = [history EXCEPT ![guest][nextCase] =
                   [pass |-> passed, failed |-> failed, isolated |-> clean, present |-> TRUE]]
    /\ nextCase' = nextCase + 1
    /\ clean' = FALSE
    /\ UNCHANGED <<guest, phase, accepted, defects, clearance>>

\* A batch response is authorized only after its final scenario ran in the
\* same guest. Missing criterion artifacts are possible even on a genuine
\* completed attempt. The report checks scope and completeness separately.
Close ==
    /\ phase = "pending"
    /\ nextCase = 3 \/ (Fault = "partial-receipt" /\ nextCase = 2)
    /\ phase' = "ready"
    /\ UNCHANGED <<guest, nextCase, clean, history, accepted, defects, clearance>>

\* Artifacts carry their source guest and criterion, independently of the
\* criterion requested in the report. Diagnostic observations are abstracted
\* out of the available set. They can never supply an artifact.
Receive(kind, target, source, scope) ==
    /\ phase = "ready" /\ ~clearance
    /\ source = guest \/ Fault = "mix-guests"
    /\ target = scope \/ Fault = "reuse-criterion"
    /\ LET r == history[source][scope[1]] IN
         /\ r.present
         /\ IF kind = "pass"
            THEN /\ scope \in r.pass
                 /\ accepted' = accepted \cup {<<target, source, scope>>}
                 /\ UNCHANGED defects
            ELSE /\ scope \in r.failed
                 /\ defects' = defects \cup {<<target, source, scope>>}
                 /\ UNCHANGED accepted
    /\ UNCHANGED <<guest, phase, nextCase, clean, history, clearance>>

Clear ==
    /\ phase = "ready" /\ defects = {}
    /\ {a[1] : a \in accepted} = Required
    /\ clearance' = TRUE
    /\ UNCHANGED <<guest, phase, nextCase, clean, history, accepted, defects>>

Next ==
    \/ Begin
    \/ Reset
    \/ \E passed, failed \in SUBSET Required : Case(passed, failed)
    \/ Close
    \/ \E kind \in {"pass", "fail"}, target, scope \in Required, source \in Guests :
           Receive(kind, target, source, scope)
    \/ Clear
    \/ UNCHANGED vars

Spec == Init /\ [][Next]_vars

CompleteReceipt ==
    phase = "ready" =>
        \A i \in Cases : history[guest][i].present /\ history[guest][i].isolated

BoundArtifacts ==
    /\ \A a \in accepted :
         /\ a[2] = guest
         /\ a[1] = a[3]
         /\ a[1] \in history[guest][a[1][1]].pass
    /\ \A a \in defects :
         /\ a[2] = guest
         /\ a[1] = a[3]
         /\ a[1] \in history[guest][a[1][1]].failed

CompleteClearance ==
    clearance =>
        /\ phase = "ready"
        /\ \A i \in Cases : history[guest][i].pass = Criteria(i)
        /\ defects = {}
===========================================================================

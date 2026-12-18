-------------------------- MODULE CodexSignals --------------------------
EXTENDS Naturals, Sequences
\* Two assignments may reuse a thread. Each identity stands for the bound
\* run, thread and turn together. Zero is an unrelated identity.
CONSTANT Runs
Identities == 0..Runs
Terminal == {"Submitted", "Blocked"}
Signals == Terminal \cup {"Uncertain", "Running", "Attention",
                         "Interrupted", "Conflict"}

\* Only terminal reports enter the log. Unknown leaves the claim occupied.
\* A log entry retains the evidence from that same read for the invariant.
\* decision is a ghost observation for the production signal comparison.
\* It never participates in a guard or supplies evidence to a later read.
Outcome(matches, signal, confirmed) ==
    IF matches /\ confirmed /\ signal \in Terminal THEN signal ELSE "Unknown"

VARIABLES active, stopped, wake, reports, decision
vars == <<active, stopped, wake, reports, decision>>
Init ==
    /\ active = 1
    /\ stopped = {}
    /\ wake = FALSE
    /\ reports = <<>>
    /\ decision = <<>>

\* A notification may prompt a fresh thread/read. It has no authority.
Notify == /\ wake' = TRUE
          /\ UNCHANGED <<active, stopped, reports, decision>>

Supervisor(id) ==
    /\ stopped' = IF id = active THEN stopped \cup {id} ELSE stopped
    /\ UNCHANGED <<active, wake, reports, decision>>

\* No cached result. A pre-stop read cannot become a post-stop read.
\* Conflict means inconsistent evidence within one final snapshot.
Read(id, signal) ==
    LET result == Outcome(id = active, signal, active \in stopped) IN
    /\ wake' = FALSE
    /\ UNCHANGED stopped
    /\ decision' = <<id = active, signal, active \in stopped, result>>
    /\ IF result # "Unknown"
       THEN /\ reports' = Append(reports,
                    [run |-> active, source |-> id, result |-> result,
                     snapshot |-> signal, confirmed |-> active \in stopped])
            /\ active' = active + 1
       ELSE UNCHANGED <<active, reports>>

Next ==
    \/ Notify
    \/ \E id \in Identities : Supervisor(id)
    \/ \E id \in Identities, signal \in Signals : Read(id, signal)
    \/ UNCHANGED vars

Safety ==
    /\ active = Len(reports) + 1
    /\ Len(reports) <= Runs
    /\ stopped \subseteq 1..active
    /\ \A i \in 1..Len(reports) :
          LET r == reports[i] IN
              /\ r.run = i /\ r.source = i
              /\ r.confirmed /\ i \in stopped
              /\ r.result = r.snapshot /\ r.result \in Terminal
=========================================================================

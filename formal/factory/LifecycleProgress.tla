----------------------- MODULE LifecycleProgress -----------------------
EXTENDS Naturals, Contract
CONSTANT Wake
ASSUME /\ {"BindInputs", "Tick", "Restart"} \subseteq Command
       /\ {"Proven", "Continue"} \subseteq Report
       /\ {"Check", "Gate", "Merge"} \subseteq Effect
       /\ {"Verified", "Merged"} \subseteq Phase

\* Two approved issues. A Code producer delivers to integration. A dependent
\* Check consumes that exact receipt and delivers evidence. The other slot
\* stays occupied by an unreadable peer. Only the service clock and eventual
\* authoritative reads for the two viable issues are fair.
VARIABLES job, turn, reply, crashed
vars == <<job, turn, reply, crashed>>
Init == /\ job = [step |-> "Ready", claim |-> "Free", generation |-> 1,
                  tested |-> 0, writes |-> 0, merged |-> 0, input |-> 0,
                  continued |-> FALSE, repaired |-> FALSE, drifted |-> FALSE]
        /\ turn \in {"Service", "Peer"} /\ reply = FALSE /\ crashed = FALSE

\* A read may be delayed arbitrarily. Only an authoritative observation
\* satisfies this request. A restart invalidates volatile replies.
External == {"Running", "Gate", "Confirm", "Waiting", "Check"}
Read == /\ job.step \in External /\ ~reply /\ reply' = TRUE
        /\ UNCHANGED <<job, turn, crashed>>
Crash == /\ ~crashed /\ crashed' = TRUE /\ reply' = FALSE /\ UNCHANGED turn
         /\ job' = IF job.claim = "Owned"
                   THEN [job EXCEPT !.claim = "Unknown"] ELSE job

\* An ambiguous worker is still the sole owner. Recover the binding by read,
\* never by a second launch or a timeout. A continuation releases the slot
\* only after the old turn stopped.
Worker ==
    IF job.claim = "Unknown" THEN job' = [job EXCEPT !.claim = "Owned"]
    ELSE \/ /\ ~job.continued
            /\ job' = [job EXCEPT !.step = "Backoff", !.claim = "Free", !.continued = TRUE]
         \/ job' = [job EXCEPT !.step = IF job.input = 0 THEN "Gate" ELSE "Check",
                             !.claim = "Free", !.tested = job.generation]

\* One failing required check and one protected-base advance can each
\* invalidate a candidate. Both return ownership to the worker with a new
\* generation. No action lets the host declare that repair succeeded.
Invalidate == [job EXCEPT !.step = "Ready", !.generation = @ + 1, !.tested = 0]
Gate ==
    \/ /\ ~job.repaired /\ job' = [Invalidate EXCEPT !.repaired = TRUE]
    \/ /\ job.tested = job.generation /\ job' = [job EXCEPT !.step = "Merge"]
Merge ==
    \/ /\ ~job.drifted /\ job' = [Invalidate EXCEPT !.drifted = TRUE]
    \/ /\ job.writes = 0 /\ job.tested = job.generation
       \* The write took effect but the acknowledgement may be lost.
       /\ job' = [job EXCEPT !.writes = @ + 1, !.step = "Confirm"]

Advance ==
    CASE job.step = "Ready" -> /\ job.claim = "Free"
                                 /\ job' = [job EXCEPT !.step = "Running", !.claim = "Owned"]
      [] job.step = "Running" -> Worker
      [] job.step = "Backoff" -> job' = [job EXCEPT !.step = "Ready"]
      [] job.step = "Gate" -> Gate
      [] job.step = "Merge" -> Merge
      [] job.step = "Confirm" -> /\ job.writes = 1
                                   /\ job' = [job EXCEPT !.merged = job.generation,
                                              !.step = "Waiting", !.tested = 0]
      [] job.step = "Waiting" -> /\ job.merged > 0
                                   /\ job' = [job EXCEPT !.input = job.merged, !.step = "Ready"]
      [] job.step = "Check" -> /\ job.tested = job.input
                                 /\ job' = [job EXCEPT !.step = "Verified"]

\* Tick includes unproductive passes. The mutation loses only the dependency
\* wake and keeps polling forever, even with the exact input available.
Tick == /\ turn' = IF turn = "Peer" THEN "Service" ELSE "Peer"
        /\ UNCHANGED crashed
        /\ IF turn = "Peer" \/ job.step = "Verified"
              \/ (job.step \in External /\ ~reply)
              \/ (job.step = "Waiting" /\ ~Wake)
           THEN UNCHANGED <<job, reply>>
           ELSE Advance /\ reply' = FALSE
Next == Tick \/ Crash \/ Read
Spec == Init /\ [][Next]_vars /\ WF_vars(Tick) /\ WF_vars(Read)

Safe == /\ (job.claim # "Free" <=> job.step = "Running")
        /\ (job.claim = "Unknown" => crashed)
        /\ job.writes \in 0..1 /\ job.generation \in 1..3
        /\ (job.writes = 1 <=> job.step = "Confirm" \/ job.merged # 0)
        /\ (job.merged # 0 => job.merged = job.generation)
        /\ (job.merged # 0 /\ job.input = 0 <=> job.step = "Waiting")
        /\ (job.input # 0 => job.input = job.merged)
        /\ (job.step \in {"Gate", "Merge", "Confirm"} => job.tested = job.generation)
        /\ (job.step \in {"Check", "Verified"} => job.tested = job.input /\ job.input # 0)
        /\ ENABLED Tick
Delivered == <>[](job.merged > 0 /\ job.step = "Verified")
=========================================================================

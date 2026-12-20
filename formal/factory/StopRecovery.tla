----------------------------- MODULE StopRecovery -----------------------------
EXTENDS Naturals, Sequences
Original == INSTANCE CodexSignals WITH Runs <- 1, active <- 1, stopped <- {}, wake <- FALSE, reports <- <<>>, decision <- <<>>
CONSTANT Legacy
VARIABLES matchedQuietReads, writeCapable, answer, outcome
state == <<matchedQuietReads, writeCapable, answer, outcome>>
Start == /\ matchedQuietReads = 0 /\ writeCapable \in BOOLEAN
         /\ answer \in {"Missing","Malformed","Submit","Block","Conflict","FailedVerification"}
         /\ outcome = "Unknown"
ReadQuiet == /\ matchedQuietReads < 2 /\ matchedQuietReads' = matchedQuietReads + 1
             /\ UNCHANGED <<outcome,writeCapable,answer>>
\* A mismatched, busy or incomplete observation invalidates the pair.
LoseProof == /\ matchedQuietReads < 2 /\ matchedQuietReads' = 0
             /\ UNCHANGED <<outcome,writeCapable,answer>>
Result == CASE answer = "Submit" -> "Submitted" [] answer = "Block" -> "Blocked"
            [] OTHER -> "Uncertain"
Settle == /\ matchedQuietReads = 2 /\ outcome = "Unknown"
          /\ LET old == Original!Outcome(TRUE,Result,TRUE)
             IN outcome' = IF Legacy \/ old # "Unknown" THEN old
                           ELSE IF writeCapable \/ answer = "FailedVerification" THEN "Blocked" ELSE "Transient"
          /\ UNCHANGED <<matchedQuietReads,writeCapable,answer>>
Step == ReadQuiet \/ LoseProof \/ Settle
Behavior == Start /\ [][Step]_state /\ WF_state(Settle)
Sound == /\ (outcome # "Unknown" => matchedQuietReads = 2)
         /\ (outcome = "Submitted" => answer = "Submit")
         /\ (outcome = "Transient" => ~writeCapable /\ answer # "FailedVerification")
EventuallyReleased == (matchedQuietReads = 2) ~> (outcome # "Unknown")
===============================================================================

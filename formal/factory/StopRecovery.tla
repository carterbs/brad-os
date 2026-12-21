----------------------------- MODULE StopRecovery -----------------------------
EXTENDS Naturals, Sequences
Original == INSTANCE CodexSignals WITH Runs <- 1, active <- 1, stopped <- {}, wake <- FALSE, reports <- <<>>, decision <- <<>>
CONSTANT Legacy, IgnoreTimer
VARIABLES matchedQuietReads, writeCapable, answer, outcome, history, available
state == <<matchedQuietReads, writeCapable, answer, outcome, history, available>>
Start == /\ matchedQuietReads = 0 /\ writeCapable \in BOOLEAN
         /\ answer \in {"Missing","Malformed","Submit","Block","Conflict","FailedVerification"}
         /\ outcome = "Unknown" /\ history \in {"Ordinary","Timer"} /\ available = FALSE
\* A provider may return any number of partial, busy or stale observations.
\* After its work ends it eventually supplies a stable complete record.
\* A display item from a wait remains in that history permanently.
Respond == /\ ~available /\ available' = TRUE
           /\ UNCHANGED <<matchedQuietReads,writeCapable,answer,outcome,history>>
Read == /\ matchedQuietReads < 2
        /\ matchedQuietReads' = IF available /\ ~(IgnoreTimer /\ history = "Timer")
                                THEN matchedQuietReads + 1 ELSE 0
        /\ UNCHANGED <<available,outcome,writeCapable,answer,history>>
\* A single earlier quiet observation is not conclusive.
Early == /\ ~available /\ matchedQuietReads = 0 /\ matchedQuietReads' = 1
         /\ UNCHANGED <<available,outcome,writeCapable,answer,history>>
Result == CASE answer = "Submit" -> "Submitted" [] answer = "Block" -> "Blocked"
            [] OTHER -> "Uncertain"
Settle == /\ matchedQuietReads = 2 /\ outcome = "Unknown"
          /\ LET old == Original!Outcome(TRUE,Result,TRUE)
             IN outcome' = IF Legacy \/ old # "Unknown" THEN old
                           ELSE IF writeCapable \/ answer = "FailedVerification" THEN "Blocked" ELSE "Transient"
          /\ UNCHANGED <<matchedQuietReads,writeCapable,answer,history,available>>
Step == Respond \/ Read \/ Early \/ Settle
Behavior == Start /\ [][Step]_state /\ WF_state(Respond) /\ WF_state(Read) /\ WF_state(Settle)
Sound == /\ (outcome # "Unknown" => available /\ matchedQuietReads = 2)
         /\ (outcome = "Submitted" => answer = "Submit")
         /\ (outcome = "Transient" => ~writeCapable /\ answer # "FailedVerification")
EventuallyReleased == <>(outcome # "Unknown")
===============================================================================

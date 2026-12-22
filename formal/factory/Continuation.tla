-------------------------- MODULE Continuation --------------------------
EXTENDS Naturals
CONSTANT TrustAdvice
VARIABLES stage, advice, facts, tries
vars == <<stage, advice, facts, tries>>
\* One task at a fixed revision. Start after confirmed stop. Observation
\* and the remote read are independent, including contradictory answers.
Init == /\ stage = "Stopped" /\ advice = "None" /\ facts = "Unknown"
        /\ tries = 0
Assess == /\ stage = "Stopped" /\ stage' = "Read"
          /\ UNCHANGED <<advice, facts, tries>>
Respond == /\ stage = "Read" /\ stage' = "Verify"
           /\ advice' \in {"Resume","Published","Escalate","Malformed"}
           /\ UNCHANGED <<facts,tries>>
Observe == /\ stage = "Verify" /\ facts = "Unknown"
           /\ facts' \in {"Owned","Verified","Held","Uncertain"}
           /\ UNCHANGED <<stage,advice,tries>>
Dispatch ==
    /\ stage = "Verify" /\ facts # "Unknown"
    /\ UNCHANGED <<advice,facts>>
    /\ IF advice = "Resume" /\ (facts = "Owned" \/ TrustAdvice)
       THEN stage' = "Repair" /\ tries' = tries + 1
       ELSE /\ stage' = IF advice = "Published" /\ facts = "Verified"
                        THEN "Check" ELSE "Held"
            /\ UNCHANGED tries
Finish == /\ stage = "Repair" /\ stage' \in {"Held","Check"}
          /\ UNCHANGED <<advice, facts, tries>>
Step == Assess \/ Respond \/ Observe \/ Dispatch \/ Finish
\* The scheduler runs, the reviewer terminates and remote inspection
\* eventually returns a result (which can explicitly be inconclusive).
Spec == Init /\ [][Step]_vars /\ WF_vars(Step)
Safe == /\ tries <= 1
        /\ (tries = 1 => facts = "Owned" /\ advice = "Resume")
        /\ (stage = "Check" /\ tries = 0 =>
              facts = "Verified" /\ advice = "Published")
Progress == /\ <>(stage \in {"Held","Check"})
            /\ ((facts = "Owned" /\ advice = "Resume") ~> (tries = 1))
            /\ ((facts = "Verified" /\ advice = "Published") ~> (stage = "Check"))
=========================================================================

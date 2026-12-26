------------------------- MODULE QaRepair -------------------------
EXTENDS Naturals
CONSTANT Strict
VARIABLES src, tests, regression, evidence, phase, grant, decision
vars == <<src,tests,regression,evidence,phase,grant,decision>>
Init == /\ src \in 0..3 /\ tests \in 0..3
        /\ regression \in 0..1 /\ evidence \in 0..1
        /\ phase = "submitted" /\ grant = FALSE /\ decision = <<>>
Eligible == src <= 2 /\ tests \in 1..2 /\ regression = 1 /\ evidence = 1
Observe == /\ phase = "submitted"
           /\ grant' = (Eligible \/ ~Strict)
           /\ decision' = <<src, tests, regression, evidence, IF grant' THEN 1 ELSE 0>>
           /\ phase' = "checked"
           /\ UNCHANGED <<src,tests,regression,evidence>>
Revise == /\ phase = "checked" /\ phase' = "revised" /\ grant' = FALSE
          /\ UNCHANGED <<src,tests,regression,evidence,decision>>
Next == Observe \/ Revise \/ (phase = "revised" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Observe) /\ WF_vars(Revise)
Safe == grant => (phase = "checked" /\ Eligible)
Progress == /\ (phase = "submitted" /\ Eligible) ~> grant
            /\ (phase = "submitted") ~> (phase = "revised")
===================================================================

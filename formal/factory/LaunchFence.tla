--------------------------- MODULE LaunchFence ---------------------------
EXTENDS Naturals
VARIABLES stage, sent, bound, reads, claim, restarted
vars == <<stage,sent,bound,reads,claim,restarted>>
Init == /\ stage \in {"legacy", "preflight"}
        /\ sent = 0 /\ bound = FALSE /\ reads = 0 /\ claim = TRUE /\ restarted = FALSE
Prepare == /\ stage = "preflight" /\ stage' = "prepared"
           /\ UNCHANGED <<sent,bound,reads,claim,restarted>>
Arm == /\ stage = "prepared" /\ stage' = "armed"
       /\ UNCHANGED <<sent,bound,reads,claim,restarted>>
Send == /\ stage = "armed" /\ sent = 0 /\ sent' = 1
        /\ UNCHANGED <<stage,bound,reads,claim,restarted>>
Seal == /\ stage \in {"preflight", "prepared"} /\ stage' = "sealed" /\ claim' = FALSE
        /\ UNCHANGED <<sent,bound,reads,restarted>>
Receipt == /\ sent = 1 /\ bound' = TRUE
           /\ UNCHANGED <<stage,sent,reads,claim,restarted>>
Observe(quiet) == /\ bound /\ claim
                  /\ reads' = IF quiet THEN reads + 1 ELSE 0
                  /\ claim' = (reads' < 2)
                  /\ UNCHANGED <<stage,sent,bound,restarted>>
Restart == /\ ~restarted /\ restarted' = TRUE
           /\ reads' = IF claim THEN 0 ELSE reads
           /\ UNCHANGED <<stage,sent,bound,claim>>
OwnerConfirmsInactive == /\ stage = "legacy" /\ claim /\ ~bound
                         /\ stage' = "ownerAbandoned" /\ claim' = FALSE
                         /\ UNCHANGED <<sent,bound,reads,restarted>>
LegacyBind == /\ stage = "legacy" /\ claim /\ ~bound
              /\ sent' = 1 /\ bound' = TRUE
              /\ UNCHANGED <<stage,reads,claim,restarted>>
Next == LegacyBind \/ OwnerConfirmsInactive \/ Prepare \/ Arm \/ Send \/ Seal \/ Receipt \/ Observe(TRUE) \/ Observe(FALSE) \/ Restart \/ UNCHANGED vars
UnsafeNext == Next \/ (/\ ~bound /\ stage # "sealed" /\ claim' = FALSE
                       /\ UNCHANGED <<stage,sent,bound,reads,restarted>>)
Safety == /\ sent <= 1 /\ (bound => sent = 1)
          /\ (stage = "sealed" => sent = 0)
          /\ (stage = "ownerAbandoned" => ~bound /\ ~claim)
          /\ (~claim => stage \in {"sealed","ownerAbandoned"} \/ (bound /\ reads = 2))
=============================================================================

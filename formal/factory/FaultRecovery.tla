-------------------------- MODULE FaultRecovery --------------------------
EXTENDS Naturals
CONSTANT Bug
\* A run or shared dependency can fail repeatedly, change failure type,
\* restart during cooldown, or recover on any probe. One Tick abstracts
\* passage to the next due probe. Success is authoritative evidence only.
VARIABLES shared, strikes, cooling, alarm, paused, decision, pulse
vars == <<shared,strikes,cooling,alarm,paused,decision,pulse>>
Bit(b) == IF b THEN 1 ELSE 0
Init == /\ shared \in BOOLEAN /\ strikes = 0 /\  cooling = FALSE /\ alarm = FALSE /\ paused = FALSE
        /\ decision = <<>> /\ pulse = FALSE
\* 0 success, 1 transient, 2 hard resource limit.
Observe(kind) ==
    /\ ~cooling
    /\ LET n == IF kind=0 THEN 0 ELSE IF kind=2 \/ strikes>=2 THEN 3 ELSE strikes+1
           isolate == n=3
       IN /\ strikes'=n /\ cooling'=isolate
          /\ paused'=(shared /\ isolate /\ Bug # "admit")
          /\ alarm'=(n>0 /\ Bug # "silent")
          /\ decision'= <<strikes,kind,Bit(shared),n,Bit(isolate),Bit(paused')>>
    /\ pulse'= ~pulse /\ UNCHANGED shared
Tick == /\ cooling /\ Bug # "stuck"
        /\ cooling'=FALSE /\ paused'=FALSE /\ pulse'= ~pulse
        /\ UNCHANGED <<strikes,alarm,shared,decision>>
Next == Tick \/ (\E k \in 0..2 : Observe(k))
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Classified == (alarm <=> strikes>0)
Bounded == /\ strikes \in 0..3 /\ (cooling => strikes=3)
           /\ (paused <=> (shared /\ cooling))
ProbeAgain == cooling ~> ~cooling
ResolveOrEscalate == (strikes \in 1..2) ~> (strikes \in {0,3})
==========================================================================

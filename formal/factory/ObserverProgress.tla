-------------------------- MODULE ObserverProgress --------------------------
EXTENDS Naturals
CONSTANT RestartFirst
VARIABLES broken, cursor, unread
slots == 1..5
vars == <<broken, cursor, unread>>
Init == /\ broken \in SUBSET slots
        /\ cursor = 1
        /\ unread = slots
\* One observation attempt, including reconnect if the socket dropped.
\* A failed read never establishes completion. Readable peers stay eligible.
Attempt == /\ unread' = IF cursor \in broken THEN unread ELSE unread \ {cursor}
           /\ cursor' = IF RestartFirst /\ cursor \in broken THEN 1 ELSE (cursor % 5) + 1
           /\ UNCHANGED broken
Spec == Init /\ [][Attempt]_vars /\ WF_vars(Attempt)
NeverAssumeStop == broken \subseteq unread
PeersObserved == <> (unread = broken)
=============================================================================

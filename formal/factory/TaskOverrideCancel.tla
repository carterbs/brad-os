---------------------- MODULE TaskOverrideCancel ----------------------
EXTENDS Naturals

CONSTANT Unsafe

\* <<issuePhase, overrideStatus, successorClaim, peerBinding, quietReads,
\*   boundTurn, lastReadTurn>>
VARIABLE state

Init ==
    state = <<"Active", "successor_running", "Successor", "Peer",
        0, "astra-turn", "unread">>

CancelIssue ==
    /\ state[1] = "Active"
    /\ state' = [state EXCEPT ![1] = "Cancelled"]

QuietStopRead ==
    /\ state[1] = "Cancelled"
    /\ state[3] = "Successor"
    /\ state[5] < 2
    /\ state' = [state EXCEPT ![5] = @ + 1, ![7] = state[6]]

ConfirmSuccessorStopped ==
    /\ state[1] = "Cancelled"
    /\ state[3] = "Successor"
    /\ state[5] = 2
    /\ state[7] = state[6]
    /\ state' = [state EXCEPT ![2] = "cancelled", ![3] = "None"]

UnsafeTerminalAudit ==
    /\ Unsafe
    /\ state[1] = "Cancelled"
    /\ state[2] = "successor_running"
    /\ state[3] = "Successor"
    /\ state[5] < 2
    /\ state' = [state EXCEPT ![2] = "cancelled"]

Next ==
    \/ CancelIssue
    \/ QuietStopRead
    \/ ConfirmSuccessorStopped
    \/ UnsafeTerminalAudit
    \/ UNCHANGED state

Safety ==
    /\ state[4] = "Peer"
    /\ state[5] \in 0..2
    /\ state[1] = "Active" => state[2] = "successor_running"
    /\ state[2] = "cancelled" =>
        state[1] = "Cancelled" /\ state[3] = "None"
            /\ state[5] = 2 /\ state[7] = state[6]
    /\ state[3] = "None" => state[2] = "cancelled"

Spec == Init /\ [][Next]_state
========================================================================

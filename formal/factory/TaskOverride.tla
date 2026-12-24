------------------------ MODULE TaskOverride ------------------------
EXTENDS Naturals, Contract

CONSTANT Unsafe, CheckpointEvidence, ResumeEnabled,
    ResumeEvidence, ResumeRoutePreserved

\* state is a finite scheduler projection:
\* <<target, phase, owner, requestStatus, overlay, stopProof, successors,
\*   actualSettings, version, unrelatedBindingIntact, boundSession,
\*   requestSeen, restarted, checkpoint, requestedSettings,
\*   checkpointEvidence, resumeEnabled>>
VARIABLE state

Init ==
    \E target \in {"Active", "Queued", "Stopped"}:
        state = <<target,
            CASE target = "Active" -> "RunningOld"
              [] target = "Queued" -> "Ready"
              [] OTHER -> "Stopped",
            IF target = "Active" THEN "Old" ELSE "None",
            "None", FALSE, target = "Stopped", 0, "Unknown", 0, TRUE,
            target # "Queued", FALSE, FALSE, "None", "None",
            CheckpointEvidence, ResumeEnabled>>

Request ==
    /\ state[4] = "None"
    /\ state[9] = 0
    /\ state[15] = "None"
    /\ IF state[1] = "Active"
          THEN state[2] = "RunningOld" /\ state[3] = "Old" /\ state[11]
          ELSE IF state[1] = "Queued"
                  THEN state[2] = "Ready" /\ state[3] = "None"
                  ELSE state[2] = "Stopped" /\ state[3] = "None"
                       /\ state[6] /\ state[11]
    /\ state' = [state EXCEPT
          ![4] = IF state[1] = "Active" THEN "CheckpointRequested" ELSE "Queued",
          ![5] = state[1] # "Active",
          ![12] = TRUE,
          ![15] = "AstraHigh",
          ![9] = 1]

CheckpointAttempt ==
    /\ state[1] = "Active"
    /\ state[4] = "CheckpointRequested"
    /\ state[3] = "Old"
    /\ state' = [state EXCEPT ![2] = "CheckpointSending", ![4] = "CheckpointSending"]

CheckpointSent ==
    /\ state[1] = "Active"
    /\ state[4] = "CheckpointSending"
    /\ state[3] = "Old"
    /\ state' = [state EXCEPT ![2] = "CheckpointSent", ![4] = "CheckpointSent"]

ProviderStopped ==
    /\ state[1] = "Active"
    /\ state[3] = "Old"
    /\ state[4] \in {"CheckpointRequested", "CheckpointSending", "CheckpointSent"}
    /\ state[6] = FALSE
    /\ state' = [state EXCEPT ![6] = TRUE]

VerifyCheckpoint ==
    /\ state[1] = "Active"
    /\ state[3] = "Old"
    /\ state[4] \in {"CheckpointRequested", "CheckpointSending", "CheckpointSent"}
    /\ state[6]
    /\ state[11]
    /\ state[16]
    /\ state' = [state EXCEPT
          ![2] = "CheckpointVerified",
          ![3] = "None",
          ![4] = "CheckpointVerified",
          ![5] = TRUE,
          ![14] = "Verified"]

BlockMissingCheckpointEvidence ==
    /\ state[1] = "Active"
    /\ state[3] = "Old"
    /\ state[4] \in {"CheckpointRequested", "CheckpointSending", "CheckpointSent"}
    /\ state[6]
    /\ ~state[16]
    /\ state' = [state EXCEPT ![2] = "Blocked", ![3] = "None", ![4] = "Blocked"]

BlockUnsupportedResume ==
    /\ state[1] = "Active"
    /\ state[3] = "None"
    /\ state[4] = "CheckpointVerified"
    /\ state[14] = "Verified"
    /\ ~state[17]
    /\ state' = [state EXCEPT ![2] = "Blocked", ![4] = "Blocked"]

BlockMissingResumeEvidence ==
    /\ state[1] = "Active"
    /\ state[3] = "None"
    /\ state[4] = "CheckpointVerified"
    /\ state[14] = "Verified"
    /\ state[17]
    /\ ~ResumeEvidence
    /\ state' = [state EXCEPT ![2] = "Blocked", ![4] = "Blocked"]

BlockRouteDroppingResume ==
    /\ state[1] = "Active"
    /\ state[3] = "None"
    /\ state[4] = "CheckpointVerified"
    /\ state[14] = "Verified"
    /\ state[17]
    /\ ResumeEvidence
    /\ ~ResumeRoutePreserved
    /\ state' = [state EXCEPT ![2] = "Blocked", ![4] = "Blocked"]

LaunchSuccessor ==
    /\ state[3] = "None"
    /\ state[7] = 0
    /\ state[5]
    /\ state[12]
    /\ IF state[1] = "Active"
          THEN state[4] = "CheckpointVerified" /\ state[14] = "Verified"
               /\ state[17] /\ ResumeEvidence /\ ResumeRoutePreserved
          ELSE state[4] = "Queued"
    /\ state' = [state EXCEPT
          ![2] = "SuccessorLaunching",
          ![3] = "Successor",
          ![4] = "SuccessorLaunching",
          ![7] = @ + 1]

VerifyEffectiveSettings ==
    /\ state[2] = "SuccessorLaunching"
    /\ state[15] = "AstraHigh"
    /\ state' = [state EXCEPT
          ![2] = "SuccessorRunning",
          ![4] = "SuccessorRunning",
          ![8] = "AstraHigh"]

MismatchedEffectiveSettings ==
    /\ state[2] = "SuccessorLaunching"
    /\ state' = [state EXCEPT ![2] = "Blocked", ![4] = "Blocked", ![8] = "Mismatch"]

Restart ==
    /\ state[13] = FALSE
    /\ state' = [state EXCEPT ![13] = TRUE]

Replay ==
    /\ state[12]
    /\ UNCHANGED state

LateOldTerminal ==
    /\ state[7] = 1
    /\ UNCHANGED state

UnsafePrematureLaunch ==
    /\ Unsafe
    /\ state[1] = "Active"
    /\ state[3] = "Old"
    /\ state[4] \in {"CheckpointRequested", "CheckpointSending", "CheckpointSent"}
    /\ state' = [state EXCEPT
          ![2] = "SuccessorLaunching",
          ![3] = "Successor",
          ![4] = "SuccessorLaunching",
          ![7] = @ + 1]

Next ==
    \/ Request
    \/ CheckpointAttempt
    \/ CheckpointSent
    \/ ProviderStopped
    \/ VerifyCheckpoint
    \/ BlockMissingCheckpointEvidence
    \/ BlockUnsupportedResume
    \/ BlockMissingResumeEvidence
    \/ BlockRouteDroppingResume
    \/ LaunchSuccessor
    \/ VerifyEffectiveSettings
    \/ MismatchedEffectiveSettings
    \/ Restart
    \/ Replay
    \/ LateOldTerminal
    \/ UnsafePrematureLaunch
    \/ UNCHANGED state

Safety ==
    /\ state[7] <= 1
    /\ state[10]
    /\ state[8] \in {"Unknown", "AstraHigh", "Mismatch"}
    /\ IF state[4] \in {"CheckpointRequested", "CheckpointSending", "CheckpointSent"}
          THEN state[1] = "Active" /\ state[3] = "Old" /\ state[7] = 0
          ELSE TRUE
    /\ IF state[4] = "CheckpointVerified"
          THEN state[3] = "None" /\ state[6] /\ state[11] /\ state[16]
          ELSE TRUE
    /\ IF state[4] \in {"SuccessorLaunching", "SuccessorRunning"}
          THEN state[3] = "Successor" /\ state[5] /\ state[7] = 1
          ELSE TRUE
    /\ IF state[4] = "SuccessorRunning" THEN state[8] = "AstraHigh" ELSE TRUE
    /\ IF state[8] = "Mismatch" THEN state[4] = "Blocked" ELSE TRUE
    /\ IF state[1] = "Active" /\ state[3] = "Successor"
          THEN state[14] = "Verified" /\ state[16] /\ state[17]
               /\ ResumeEvidence /\ ResumeRoutePreserved
          ELSE TRUE

Spec == Init /\ [][Next]_state
====================================================================

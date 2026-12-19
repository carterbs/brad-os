--------------------------- MODULE Contract ---------------------------
Revision == "aa512aeec41cd638c2b05848b91aaa35912a62e0345e3ee1bc20f512f170a7d4"
Actor == {"Dot", "Provider", "Worker"}
Kind == {"Planning", "Code", "Check", "Review", "Integration"}
Role == {"Foreman", "Planner", "Worker", "Inspector", "Integrator"}
Model == {"Luna", "Sol", "Astra"}
Phase == {"Planning", "Active", "Verified", "Candidate", "Merging", "Merged", "Blocked", "Cancelling", "Cancelled"}
Status == {"Waiting", "Ready", "Assigned", "Checking", "Integrating", "Satisfied", "Backoff", "Blocked"}
RunPhase == {"Launching", "Running", "Unknown", "Draining", "Stopped"}
Command == {"Tick", "Recover", "Restart", "Propose", "Agree", "Amend", "Revise", "Hold", "RecoverTask", "Resolve", "Cancel", "CancelObserved", "Capacity", "Observe", "Attention", "Usage", "Receipt", "WithdrawMerge", "Feedback", "ContinueArtifact", "Release", "OverrideTask", "CheckpointAttempt", "CheckpointAck"}
Report == {"Started", "Unknown", "Submitted", "Transient", "Blocked", "Cancelled", "Plan", "StartedSettings", "Checkpointed"}
Effect == {"Launch", "Observe", "Cancel", "Check", "Publish", "Pr", "Gate", "Merge", "Release", "Checkpoint"}
OverrideTarget == {"Queued", "Running", "Stopped"}
OverrideStatus == {"Queued", "CheckpointRequested", "CheckpointSending", "CheckpointSent", "CheckpointVerified", "SuccessorLaunching", "SuccessorRunning", "Completed", "Blocked", "Cancelled", "Superseded"}
Receipt == {"PrClosed", "Failed", "Verified", "Published", "LostRace", "PullRequest", "Evidence", "BaseChanged", "Merged", "Unknown", "Absent"}
ReleaseInput == {"Baseline", "Commit", "Demand", "Retry", "Supersede", "Receipt"}
MainChange == {"Issue", "Other", "Revert"}
ReleaseAction == {"MacQa", "Upload", "Lookup", "PollGroup"}
ReleaseStatus == {"Verified", "Failed", "Unknown", "Absent", "Processing", "TesterAccess"}
=======================================================================

--------------------------- MODULE Contract ---------------------------
Actor == {"Reconciler", "Dot", "Provider", "Worker"}
Kind == {"Planning", "Code", "Check", "Review", "Integration"}
OutputKind == {"Change", "Evidence", "Artifact", "Integration"}
Destination == {"Verified", "Integration"}
Role == {"Foreman", "Planner", "Worker", "Inspector", "Integrator"}
Model == {"Luna", "Sol", "Astra"}
Phase == {"Planning", "Active", "Verified", "Candidate", "Merging", "Merged", "Blocked", "Cancelling", "Cancelled"}
Status == {"Waiting", "Ready", "Assigned", "Checking", "Integrating", "Satisfied", "Backoff", "Blocked"}
RunPhase == {"Launching", "Running", "Unknown", "Escalated", "Draining", "Stopped"}
Command == {"ReconcileIssueHead", "ResumeStopped", "BindInputs", "Tick", "Recover", "Restart", "Propose", "SetTaskModel", "Agree", "Amend", "Revise", "Hold", "ProjectConflict", "RetireUnbound", "RecoverTask", "Resolve", "Cancel", "CancelObserved", "Capacity", "Observe", "Attention", "Usage", "Receipt", "WithdrawMerge", "Feedback", "ContinueArtifact", "Release", "OverrideTask", "CheckpointAttempt", "CheckpointAck"}
Report == {"Started", "Unknown", "Escalate", "Submitted", "Proven", "Continue", "Finding", "Transient", "Blocked", "Cancelled", "Plan", "StartedSettings", "Checkpointed"}
Effect == {"Launch", "Observe", "Cancel", "Check", "Publish", "Pr", "Gate", "Merge", "Release", "Checkpoint"}
OverrideTarget == {"Queued", "Running", "Stopped"}
OverrideStatus == {"Queued", "CheckpointRequested", "CheckpointSending", "CheckpointSent", "CheckpointVerified", "SuccessorLaunching", "SuccessorRunning", "Completed", "Blocked", "Cancelled", "Superseded"}
Receipt == {"PrClosed", "Failed", "Verified", "Published", "PublishedRepair", "LostRace", "PullRequest", "Evidence", "BaseChanged", "Merged", "Unknown", "Absent"}
ReleaseInput == {"Baseline", "Commit", "Demand", "Retry", "Supersede", "Receipt"}
MainChange == {"Issue", "Other", "Revert"}
ReleaseAction == {"MacQa", "Upload", "Lookup", "PollGroup"}
ReleaseStatus == {"Verified", "Failed", "Unknown", "Absent", "Processing", "TesterAccess"}
=======================================================================

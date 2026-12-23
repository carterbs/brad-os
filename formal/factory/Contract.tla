--------------------------- MODULE Contract ---------------------------
Revision == "69e2d96269c9e45aece06855518a0e3502f23c3dc7848fcd691024fa7b7a167f"
Actor == {"Reconciler", "Dot", "Provider", "Worker"}
Kind == {"Planning", "Code", "Check", "Review", "Integration"}
OutputKind == {"Change", "Evidence", "Artifact", "Integration"}
Destination == {"Verified", "Integration"}
Role == {"Foreman", "Planner", "Worker", "Inspector", "Integrator"}
Model == {"Luna", "Sol", "Astra"}
Phase == {"Planning", "Active", "Verified", "Candidate", "Merging", "Merged", "Blocked", "Cancelling", "Cancelled"}
Status == {"Waiting", "Ready", "Assigned", "Checking", "Integrating", "Satisfied", "Backoff", "Blocked"}
RunPhase == {"Launching", "Running", "Unknown", "Escalated", "Draining", "Stopped"}
Command == {"ReconcileIssueHead", "ResumeStopped", "BindInputs", "Tick", "Recover", "Restart", "Propose", "SetTaskModel", "Agree", "Amend", "Revise", "Hold", "ProjectConflict", "RetireUnbound", "RecoverTask", "Resolve", "Cancel", "CancelObserved", "Capacity", "Observe", "Attention", "Usage", "Receipt", "WithdrawMerge", "Feedback", "ContinueArtifact", "Release"}
Report == {"Started", "Unknown", "Escalate", "Submitted", "Proven", "Continue", "Finding", "Transient", "Blocked", "Cancelled", "Plan"}
Effect == {"Launch", "Observe", "Cancel", "Check", "Publish", "Pr", "Gate", "Merge", "Release"}
Receipt == {"PrClosed", "Failed", "Verified", "Published", "PublishedRepair", "LostRace", "PullRequest", "Evidence", "BaseChanged", "Merged", "Unknown", "Absent"}
ReleaseInput == {"Baseline", "Commit", "Demand", "Retry", "Supersede", "Receipt"}
MainChange == {"Issue", "Other", "Revert"}
ReleaseAction == {"MacQa", "Upload", "Lookup", "PollGroup"}
ReleaseStatus == {"Verified", "Failed", "Unknown", "Absent", "Processing", "TesterAccess"}
=======================================================================

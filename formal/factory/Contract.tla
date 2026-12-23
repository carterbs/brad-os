--------------------------- MODULE Contract ---------------------------
Revision == "2bbbeee7ddf7f4306c3f5d1c96713b3f81cb3517cf21eb67f432d376fc9a9388"
Actor == {"Reconciler", "Dot", "Provider", "Worker"}
Kind == {"Planning", "Code", "Check", "Review", "Integration"}
OutputKind == {"Change", "Evidence", "Artifact", "Integration"}
Destination == {"Verified", "Integration"}
Role == {"Foreman", "Planner", "Worker", "Inspector", "Integrator"}
Model == {"Luna", "Sol", "Astra"}
Phase == {"Planning", "Active", "Verified", "Candidate", "Merging", "Merged", "Blocked", "Cancelling", "Cancelled"}
Status == {"Waiting", "Ready", "Assigned", "Checking", "Integrating", "Satisfied", "Backoff", "Blocked"}
RunPhase == {"Launching", "Running", "Unknown", "Escalated", "Draining", "Stopped"}
Command == {"ReconcileIssueHead", "ResumeStopped", "BindInputs", "Tick", "Recover", "Restart", "Propose", "SetTaskModel", "Agree", "Amend", "Revise", "Hold", "RetireUnbound", "RecoverTask", "Resolve", "Cancel", "CancelObserved", "Capacity", "Observe", "Attention", "Usage", "Receipt", "WithdrawMerge", "Feedback", "ContinueArtifact", "Release"}
Report == {"Started", "Unknown", "Escalate", "Submitted", "Proven", "Continue", "Finding", "Transient", "Blocked", "Cancelled", "Plan"}
Effect == {"Launch", "Observe", "Cancel", "Check", "Publish", "Pr", "Gate", "Merge", "Release"}
Receipt == {"PrClosed", "Failed", "Verified", "Published", "PublishedRepair", "LostRace", "PullRequest", "Evidence", "BaseChanged", "Merged", "Unknown", "Absent"}
ReleaseInput == {"Baseline", "Commit", "Demand", "Retry", "Supersede", "Receipt"}
MainChange == {"Issue", "Other", "Revert"}
ReleaseAction == {"MacQa", "Upload", "Lookup", "PollGroup"}
ReleaseStatus == {"Verified", "Failed", "Unknown", "Absent", "Processing", "TesterAccess"}
=======================================================================

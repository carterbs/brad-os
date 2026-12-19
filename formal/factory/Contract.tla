--------------------------- MODULE Contract ---------------------------
Revision == "8968df5f8f5019c5066aea7c560c0f5ce08c6a8ccbbd69de9a69f90db2712213"
Actor == {"Reconciler", "Dot", "Provider", "Worker"}
Kind == {"Planning", "Code", "Check", "Review", "Integration"}
Role == {"Foreman", "Planner", "Worker", "Inspector", "Integrator"}
Model == {"Luna", "Sol", "Astra"}
Phase == {"Planning", "Active", "Verified", "Candidate", "Merging", "Merged", "Blocked", "Cancelling", "Cancelled"}
Status == {"Waiting", "Ready", "Assigned", "Checking", "Integrating", "Satisfied", "Backoff", "Blocked"}
RunPhase == {"Launching", "Running", "Unknown", "Draining", "Stopped"}
Command == {"ReconcileIssueHead", "Tick", "Recover", "Restart", "Propose", "Agree", "Amend", "Revise", "Hold", "RecoverTask", "Resolve", "Cancel", "CancelObserved", "Capacity", "Observe", "Attention", "Usage", "Receipt", "WithdrawMerge", "Feedback", "ContinueArtifact", "Release"}
Report == {"Started", "Unknown", "Submitted", "Transient", "Blocked", "Cancelled", "Plan"}
Effect == {"Launch", "Observe", "Cancel", "Check", "Publish", "Pr", "Gate", "Merge", "Release"}
Receipt == {"PrClosed", "Failed", "Verified", "Published", "LostRace", "PullRequest", "Evidence", "BaseChanged", "Merged", "Unknown", "Absent"}
ReleaseInput == {"Baseline", "Commit", "Demand", "Retry", "Supersede", "Receipt"}
MainChange == {"Issue", "Other", "Revert"}
ReleaseAction == {"MacQa", "Upload", "Lookup", "PollGroup"}
ReleaseStatus == {"Verified", "Failed", "Unknown", "Absent", "Processing", "TesterAccess"}
=======================================================================

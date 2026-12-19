--------------------------- MODULE Contract ---------------------------
Revision == "efba0178b600ce2aa838dab0bd79f8e590475eb311cebc9632fe5ab9d77f98e2"
Actor == {"Dot", "Provider", "Worker"}
Kind == {"Planning", "Code", "Check", "Review", "Integration"}
Role == {"Foreman", "Planner", "Worker", "Inspector", "Integrator"}
Model == {"Luna", "Sol", "Astra"}
Phase == {"Planning", "Active", "Verified", "Candidate", "Merging", "Merged", "Blocked", "Cancelling", "Cancelled"}
Status == {"Waiting", "Ready", "Assigned", "Checking", "Integrating", "Satisfied", "Backoff", "Blocked"}
RunPhase == {"Launching", "Running", "Unknown", "Draining", "Stopped"}
Command == {"Tick", "Recover", "Restart", "Propose", "Reject", "Agree", "Amend", "Revise", "Hold", "Resolve", "Cancel", "CancelObserved", "Capacity", "Observe", "Attention", "Usage", "Receipt", "WithdrawMerge", "Feedback", "ContinueArtifact", "Release"}
Report == {"Started", "Unknown", "Submitted", "Transient", "Blocked", "Cancelled", "Plan"}
Effect == {"Launch", "Observe", "Cancel", "Check", "Publish", "Pr", "Gate", "Merge", "Release"}
Receipt == {"PrClosed", "Failed", "Verified", "Published", "LostRace", "PullRequest", "Evidence", "BaseChanged", "Merged", "Unknown", "Absent"}
ReleaseInput == {"Baseline", "Commit", "Demand", "Retry", "Supersede", "Receipt"}
MainChange == {"Issue", "Other", "Revert"}
ReleaseAction == {"MacQa", "Upload", "Lookup", "PollGroup"}
ReleaseStatus == {"Verified", "Failed", "Unknown", "Absent", "Processing", "TesterAccess"}
=======================================================================

--------------------------- MODULE Contract ---------------------------
Revision == "904c06433e531b1c3ecc3b9fb0a827a34350e9ff72484331163bc3c4bc341ec8"
Actor == {"Dot", "Provider", "Worker"}
Kind == {"Planning", "Code", "Check", "Review"}
Model == {"Luna", "Sol", "Astra"}
Phase == {"Planning", "Active", "Candidate", "Merging", "Merged", "Blocked", "Cancelling", "Cancelled"}
Status == {"Waiting", "Ready", "Assigned", "Checking", "Integrating", "Satisfied", "Backoff", "Blocked"}
RunPhase == {"Launching", "Running", "Unknown", "Draining", "Stopped"}
Command == {"Tick", "Recover", "Restart", "Propose", "Agree", "Amend", "Revise", "Hold", "Resolve", "Cancel", "CancelObserved", "Capacity", "Observe", "Usage", "Receipt", "WithdrawMerge", "Feedback", "Release"}
Report == {"Started", "Unknown", "Submitted", "Transient", "Blocked", "Cancelled", "Plan"}
Effect == {"Launch", "Observe", "Cancel", "Check", "Publish", "Pr", "Gate", "Merge", "Release"}
Receipt == {"Failed", "Verified", "Published", "LostRace", "PullRequest", "Evidence", "BaseChanged", "Merged", "Unknown", "Absent"}
ReleaseInput == {"Baseline", "Commit", "Demand", "Retry", "Supersede", "Receipt"}
MainChange == {"Issue", "Other", "Revert"}
ReleaseAction == {"MacQa", "Upload", "Lookup", "PollGroup"}
ReleaseStatus == {"Verified", "Failed", "Unknown", "Absent", "Processing", "TesterAccess"}
=======================================================================

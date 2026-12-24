----------------------------- MODULE Delivery -----------------------------
EXTENDS Naturals, Sequences, FiniteSets

\* Each issue can incorporate two distinct patches. A revision is its
\* position on the append-only issue branch (0 is the initial base).
\* Main is a separate first-parent log. Its length is the observed base.
Issues == 1..2
Patches == 1..2
Threshold == 2

VARIABLES agreed, refs, evidence, main, confirmed,
          frozen, tested, uploaded, access, notices

work == <<agreed, refs, evidence, main, confirmed>>
release == <<frozen, tested, uploaded, access, notices>>
vars == <<work, release>>

IssueHead(i) == Len(refs[i])
Merged == {main[k].issue : k \in 1..Len(main)}
Boundary == IF notices = <<>> THEN 0 ELSE notices[Len(notices)]
Open(i) == i \in agreed \ Merged

Init ==
    /\ agreed = {}
    /\ refs = [i \in Issues |-> <<>>]
    /\ evidence = [i \in Issues |-> <<0,0>>]
    /\ main = <<>>
    /\ confirmed = 0
    /\ frozen = 0
    /\ tested = {}
    /\ uploaded = {}
    /\ access = {}
    /\ notices = <<>>

Agree(i) ==
    /\ agreed' = agreed \cup {i}
    /\ UNCHANGED <<refs, evidence, main, confirmed, release>>

\* All candidates prepared against any observed parent remain deliverable.
\* A lost CAS or a duplicate is a stutter. The losing patch can be prepared
\* again with a new expected parent. Persist the parent as a safety witness.
Publish(i, patch, parent) ==
    /\ Open(i)
    /\ parent = IssueHead(i)
    /\ \A k \in 1..IssueHead(i) : refs[i][k].patch # patch
    /\ refs' = [refs EXCEPT ![i] = Append(@, [patch |-> patch, parent |-> parent])]
    /\ UNCHANGED <<agreed, evidence, main, confirmed, release>>

\* Review records the protected PR gate, including GitHub mergeability.
\* After an append, GitHub evaluates a clean merge against the new tip.
\* This does not rerun worker QA or change the checked issue head.
Review(i) ==
    /\ Open(i)
    /\ IssueHead(i) > 0
    /\ evidence' = [evidence EXCEPT ![i] = <<IssueHead(i), Len(main)>>]
    /\ UNCHANGED <<agreed, refs, main, confirmed, release>>

Merge(i) ==
    /\ Open(i)
    /\ IssueHead(i) > 0
    /\ evidence[i] = <<IssueHead(i), Len(main)>>
    /\ main' = Append(main, [issue |-> i, reviewed |-> evidence[i]])
    /\ UNCHANGED <<agreed, refs, evidence, confirmed, release>>

\* A lost merge response leaves main ahead of the local verified prefix.
\* Reconciliation consumes a contiguous prefix, never callback arrival order.
Confirm ==
    /\ confirmed < Len(main)
    /\ confirmed' = confirmed + 1
    /\ UNCHANGED <<agreed, refs, evidence, main, release>>

\* Early means authenticated demand or quiet expiry. The resulting frozen
\* index identifies both the immutable SHA and the ordered member prefix.
Freeze(early) ==
    /\ frozen = 0
    /\ confirmed > Boundary
    /\ early \/ confirmed >= Boundary + Threshold
    /\ frozen' = IF confirmed >= Boundary + Threshold
                 THEN Boundary + Threshold ELSE confirmed
    /\ UNCHANGED <<work, tested, uploaded, access, notices>>

\* Failed QA cannot add a tested revision. Duplicate successes are harmless.
PassQA ==
    /\ frozen > 0
    /\ tested' = tested \cup {frozen}
    /\ UNCHANGED <<work, frozen, uploaded, access, notices>>

Upload ==
    /\ frozen \in tested
    /\ uploaded' = uploaded \cup {frozen}
    /\ UNCHANGED <<work, frozen, tested, access, notices>>

TesterAccess(k) ==
    /\ k \in uploaded
    /\ access' = access \cup {k}
    /\ UNCHANGED <<work, frozen, tested, uploaded, notices>>

Available(k) ==
    /\ k = frozen
    /\ k \in access
    /\ notices' = Append(notices, k)
    /\ frozen' = 0
    /\ UNCHANGED <<work, tested, uploaded, access>>

Next ==
    \/ \E i \in Issues :
         \/ Agree(i)
         \/ \E patch \in Patches, parent \in 0..1 : Publish(i, patch, parent)
         \/ Review(i)
         \/ Merge(i)
    \/ Confirm
    \/ \E early \in BOOLEAN : Freeze(early)
    \/ PassQA
    \/ Upload
    \/ \E k \in 1..2 : TesterAccess(k) \/ Available(k)
    \/ UNCHANGED vars

Safety ==
    /\ \A i \in Issues :
        /\ IssueHead(i) > 0 => i \in agreed
        /\ Cardinality({refs[i][k].patch : k \in 1..IssueHead(i)}) = IssueHead(i)
        /\ \A k \in 1..IssueHead(i) : refs[i][k].parent = k - 1
    /\ Merged \subseteq agreed
    /\ Cardinality(Merged) = Len(main)
    /\ \A k \in 1..Len(main) :
        /\ IssueHead(main[k].issue) > 0
        /\ main[k].reviewed = <<IssueHead(main[k].issue), k - 1>>
    /\ Boundary <= confirmed
    /\ confirmed <= Len(main)
    /\ frozen = 0 \/ (Boundary < frozen /\ frozen <= confirmed)
    /\ tested \subseteq ({notices[k] : k \in 1..Len(notices)} \cup ({frozen} \ {0}))
    /\ uploaded \subseteq tested
    /\ access \subseteq uploaded
    /\ \A k \in 1..Len(notices) : notices[k] \in access
    /\ \A k \in 2..Len(notices) : notices[k-1] < notices[k]
=============================================================================

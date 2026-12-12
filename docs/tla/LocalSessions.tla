------------------------ MODULE LocalSessions ------------------------
EXTENDS Naturals

\* Exit, confirm, write failures and concurrent input must not forward a
\* local draft or publish half of a session switch.
CONSTANTS Reserve, GuardQueue, Wait, Confirm, Commit, KeepDraft
VARIABLES state, kind, busy, sent, consent, published, switched, held
vars == <<state,kind,busy,sent,consent,published,switched,held>>

Init ==
    /\ state = "typing" /\ kind \in {"clone","import","info"} /\ busy \in BOOLEAN
    /\ sent = FALSE /\ consent = FALSE /\ published = FALSE /\ switched = FALSE /\ held = FALSE

Enqueue ==
    /\ state = "typing" /\ state' = "done" /\ held' = GuardQueue
    /\ sent' = ~GuardQueue
    /\ UNCHANGED <<kind,busy,consent,published,switched>>

Restore ==
    /\ state = "typing" /\ busy /\ state' = "done" /\ held' = KeepDraft
    /\ sent' = ~KeepDraft
    /\ UNCHANGED <<kind,busy,consent,published,switched>>

Enter ==
    /\ state = "typing" /\ sent' = ~Reserve
    /\ state' = IF ~Reserve \/ kind = "info" \/ (Wait /\ busy) THEN "done"
                ELSE IF kind = "import" /\ Confirm THEN "asking" ELSE "prepare"
    /\ UNCHANGED <<kind,busy,consent,published,switched,held>>

Decide ==
    /\ state = "asking" /\ consent' \in BOOLEAN
    /\ state' = IF consent' THEN "prepare" ELSE "done"
    /\ UNCHANGED <<kind,busy,sent,published,switched,held>>

Publish ==
    /\ state = "prepare" /\ published' \in BOOLEAN
    /\ switched' = (published' \/ ~Commit) /\ state' = "done"
    /\ UNCHANGED <<kind,busy,sent,consent,held>>

Next == Enqueue \/ Restore \/ Enter \/ Decide \/ Publish
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Local == ~sent
Idle == switched => ~busy
Consent == (switched /\ kind = "import") => consent
Atomic == switched = published
Settles == <>(state = "done")
======================================================================

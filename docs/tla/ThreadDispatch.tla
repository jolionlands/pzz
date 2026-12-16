------------------------- MODULE ThreadDispatch -------------------------
EXTENDS Naturals

\* The single child slot of the interactive /run command. Each spawned
\* worker is joined by the UI or by the owning Run on teardown. A stop
\* request may lose a race with a successful answer. Publishing terminal
\* state and detaching are serialized by fg_mu. The terminal release is
\* acquired before the UI checks whether ownership was transferred.
VARIABLES stage, slot, detached, stop, closing, joined, answer, spawned, monitor
vars == <<stage, slot, detached, stop, closing, joined, answer, spawned, monitor>>
Active == stage \in {"running", "review"}
Settled == stage \in {"done", "failed", "canceled"}
Init ==
    /\ stage = "new" /\ slot = FALSE /\ detached = FALSE /\ stop = FALSE /\ closing = FALSE
    /\ monitor = "idle" /\ joined = 0 /\ answer = FALSE /\ spawned = FALSE

Start ==
    /\ stage = "new"
    /\ \/ /\ stage' = "running" /\ slot' = TRUE /\ spawned' = TRUE
       \/ /\ stage' = "failed" /\ slot' = FALSE /\ spawned' = FALSE
    /\ UNCHANGED <<monitor, detached, stop, closing, joined, answer>>

Detach ==
    /\ slot /\ Active /\ ~detached /\ ~stop /\ ~closing
    /\ detached' = TRUE
    /\ UNCHANGED <<monitor, stage, slot, stop, closing, joined, answer, spawned>>

Stop ==
    /\ Active /\ ~stop /\ ~closing /\ stop' = TRUE
    /\ UNCHANGED <<monitor, stage, slot, detached, closing, joined, answer, spawned>>

\* After RPC, an optional review owns a monitor. Stop, teardown or
\* the review deadline may abort it. No publication precedes its join.
Review ==
    /\ stage = "running" /\ ~stop /\ ~closing
    /\ stage' = "review" /\ monitor' = "armed"
    /\ UNCHANGED <<slot, detached, stop, closing, joined, answer, spawned>>
Abort ==
    /\ stage = "review" /\ monitor = "armed"
    /\ monitor' = "aborted"
    /\ UNCHANGED <<stage, slot, detached, stop, closing, joined, answer, spawned>>
JoinMonitor ==
    /\ stage = "review" /\ monitor \in {"armed", "aborted"}
    /\ monitor' = "joined"
    /\ UNCHANGED <<stage, slot, detached, stop, closing, joined, answer, spawned>>
Finish ==
    /\ stage = "running" \/ (stage = "review" /\ monitor = "joined")
    /\ stage' \in (IF stop THEN {"done", "failed", "canceled"} ELSE {"done", "failed"})
    /\ UNCHANGED <<monitor, slot, detached, stop, closing, joined, answer, spawned>>

Poll ==
    /\ slot /\ ~closing /\ (detached \/ Settled)
    /\ slot' = FALSE
    /\ IF detached THEN UNCHANGED <<answer, joined>>
       ELSE /\ answer' = TRUE /\ joined' = joined + 1
    /\ UNCHANGED <<monitor, stage, detached, stop, closing, spawned>>

\* The controller exits before Run.deinit requests stop and joins any
\* remaining handle. Teardown need not wait for a poll.
Shutdown ==
    /\ stage # "new" /\ ~closing /\ closing' = TRUE /\ slot' = FALSE
    /\ stop' = (stop \/ Active)
    /\ UNCHANGED <<monitor, stage, detached, joined, answer, spawned>>

Reap ==
    /\ closing /\ spawned /\ joined = 0 /\ Settled /\ joined' = joined + 1
    /\ UNCHANGED <<monitor, stage, slot, detached, stop, closing, answer, spawned>>

Done == closing /\ Settled /\ (~spawned \/ joined = 1)
Next == Review \/ Abort \/ JoinMonitor \/ Start \/ Detach \/ Stop \/ Finish \/ Poll \/ Shutdown \/ Reap
        \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
SingleJoin == joined <= 1 /\ (joined = 1 => spawned /\ Settled /\ ~slot)
NoStaleReply == answer => (joined = 1 /\ ~detached)
Owner == spawned /\ joined = 0 => (slot \/ detached \/ closing)
ReviewOwnership ==
    /\ (monitor \in {"armed", "aborted"} => stage = "review" /\ spawned /\ joined = 0)
    /\ (Settled => monitor \in {"idle", "joined"})
Drained == <>Done
=============================================================================

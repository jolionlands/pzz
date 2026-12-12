--------------------- MODULE LiveCompletion ---------------------
EXTENDS Naturals
CONSTANTS CheckUnread, KeepDraft, WarnOnce, KeepHold
VARIABLES worker, ui, waiting, wake, warnings, draft, failed, lost
vars == <<worker, ui, waiting, wake, warnings, draft, failed, lost>>

Init == /\ worker = 0 /\ ui = "idle" /\ waiting = {} /\ wake = FALSE
        /\ failed \in BOOLEAN /\ warnings = 0 /\ draft = "queued" /\ lost = FALSE

\* The worker can produce another event between a UI drain and collection.
Post(item) ==
    /\ worker' = worker + 1 /\ waiting' = waiting \cup {item} /\ wake' = TRUE
    /\ UNCHANGED <<ui, warnings, draft, failed, lost>>

Write ==
    \/ worker = 0 /\ Post("text")
    \/ worker \in {1, 2} /\
       IF failed /\ (worker = 1 \/ ~WarnOnce)
       THEN Post("warning")
       ELSE /\ worker' = worker + 1
            /\ UNCHANGED <<ui, waiting, wake, warnings, draft, failed, lost>>
    \/ worker = 3 /\ Post("agent")
    \/ worker = 4 /\ Post("note")
    \/ /\ worker = 5 /\ worker' = 6 /\ wake' = TRUE
       /\ UNCHANGED <<ui, waiting, warnings, draft, failed, lost>>

Drain(item, next) ==
    /\ ui = item /\ ui' = next /\ waiting' = waiting \ {item}
    /\ warnings' = IF item = "warning" /\ item \in waiting THEN warnings + 1 ELSE warnings
    /\ UNCHANGED <<worker, wake, draft, failed, lost>>

CanJoin == worker = 6 /\ (CheckUnread => waiting = {})

Handle ==
    \/ /\ ui = "idle" /\ wake /\ wake' = FALSE /\ ui' = "text"
       /\ UNCHANGED <<worker, waiting, warnings, draft, failed, lost>>
    \/ Drain("text", "warning") \/ Drain("warning", "note") \/ Drain("note", "agent") \/ Drain("agent", "collect")
    \/ /\ ui = "collect" /\ ~CanJoin /\ ui' = "idle" /\ wake' = (wake \/ worker = 6)
       /\ UNCHANGED <<worker, waiting, warnings, draft, failed, lost>>
    \/ /\ ui = "collect" /\ CanJoin /\ ui' = "collected" /\ lost' = (waiting # {})
       /\ draft' = IF failed /\ KeepDraft THEN "queued" ELSE "sent"
       /\ UNCHANGED <<worker, waiting, warnings, wake, failed>>

    \/ /\ ui = "collected" /\ ui' = "joined"
       /\ draft' = IF KeepHold THEN draft ELSE "sent"
       /\ UNCHANGED <<worker, waiting, warnings, wake, failed, lost>>

Next == Write \/ Handle \/ (ui = "joined" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Write) /\ WF_vars(Handle)
NoLostEvents == ~lost
AtMostOnce == warnings <= 1
VisibleFailure == ui = "joined" /\ failed => warnings = 1
DraftSafe == ui \in {"collected", "joined"} => (failed <=> draft = "queued")
Completes == <>(ui = "joined")
================================================================

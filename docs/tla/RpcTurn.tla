------------------------ MODULE RpcTurn ------------------------
EXTENDS Naturals
CONSTANTS JoinOnExit, NotifyOnFinish, SerializeOutput
VARIABLES owner, worker, reader, canceled, writes, request, queued

vars == <<owner, worker, reader, canceled, writes, request, queued>>

Init == /\ owner = "dispatch" /\ worker = "running" /\ reader = "reading"
        /\ canceled = FALSE /\ writes = {} /\ request = "owned" /\ queued = TRUE

\* EOF does not complete the provider. The caller waits until the worker
\* finishes, even when no further command can wake it.
Eof == /\ reader = "reading" /\ reader' = "eof"
       /\ UNCHANGED <<owner, worker, canceled, writes, request, queued>>

Wait == /\ owner = "dispatch" /\ worker = "running" /\ reader = "eof"
        /\ "reply" \notin writes /\ owner' = "waiting"
        /\ UNCHANGED <<worker, reader, canceled, writes, request, queued>>

\* A prompt is copied before the pending queue is changed.
Clear == /\ owner = "dispatch" /\ queued /\ queued' = FALSE
         /\ UNCHANGED <<owner, worker, reader, canceled, writes, request>>

Stop == /\ owner = "dispatch" /\ worker = "running" /\ ~canceled
        /\ canceled' = TRUE
        /\ UNCHANGED <<owner, worker, reader, writes, request, queued>>

BeginRecord(who) ==
    /\ who \notin writes /\ (SerializeOutput => writes = {})
    /\ IF who = "reply" THEN owner = "dispatch" ELSE worker = "running"
    /\ writes' = writes \cup {who}
    /\ UNCHANGED <<owner, worker, reader, canceled, request, queued>>

EndRecord(who) ==
    /\ who \in writes /\ writes' = writes \ {who}
    /\ UNCHANGED <<owner, worker, reader, canceled, request, queued>>

Fail == /\ owner = "dispatch" /\ "reply" \notin writes
        /\ owner' = IF JoinOnExit THEN "closing" ELSE "released"
        /\ canceled' = TRUE
        /\ UNCHANGED <<worker, reader, writes, request, queued>>

Complete == /\ worker = "running" /\ "event" \notin writes
            /\ worker' = "finished"
            /\ owner' = IF owner = "waiting" /\ NotifyOnFinish THEN "dispatch" ELSE owner
            /\ UNCHANGED <<reader, canceled, writes, request, queued>>

Join == /\ worker = "finished" /\ owner \in {"dispatch", "closing"} /\ writes = {}
        /\ worker' = "joined" /\ owner' = "closing" /\ request' = "freed"
        /\ UNCHANGED <<reader, canceled, writes, queued>>

Shutdown == /\ worker = "joined" /\ owner = "closing"
            /\ reader' = "joined" /\ owner' = "released"
            /\ UNCHANGED <<worker, canceled, writes, request, queued>>

Records == \E who \in {"reply", "event"} : BeginRecord(who) \/ EndRecord(who)
Next == Wait \/ Eof \/ Clear \/ Stop \/ Records \/ Fail \/ Complete \/ Join \/ Shutdown
        \/ (owner = "released" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ SF_vars(Complete) /\ SF_vars(Join) /\ WF_vars(Shutdown)
        /\ (\A who \in {"reply", "event"} : WF_vars(EndRecord(who)))
JoinedBeforeRelease == owner = "released" => worker = "joined" /\ reader = "joined"
NoLostWake == owner = "waiting" => worker = "running"
NoInterleaving == writes # {"event", "reply"}
RequestOwned == request = "freed" <=> worker = "joined"
Terminates == <>(owner = "released")
================================================================

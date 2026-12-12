------------------------- MODULE RpcQueueUpdate -------------------------
EXTENDS Naturals, Sequences

\* Two concurrent queue writers. Each adds one message and either publishes
\* it or rolls it back on error. ToolSteering checks which items a claim owns.
CONSTANTS Reserve, ReleaseQueue, Rollback, BeforeAck
VARIABLES phase, output, queue, pending, offered, visible, ack
vars == <<phase, output, queue, pending, offered, visible, ack>>
Writers == {1,2}
Init ==
    /\ phase = [i \in Writers |-> "ready"]
    /\ output = 0 /\ queue = 0 /\ pending = <<>>
    /\ offered = [i \in Writers |-> <<>>] /\ visible = <<>> /\ ack = {}

Edit(i) ==
    /\ phase[i] = "ready" /\ queue = 0 /\ (output = 0 \/ ~Reserve)
    /\ phase' = [phase EXCEPT ![i] = "writing"]
    /\ output' = i /\ queue' = IF ReleaseQueue THEN 0 ELSE i
    /\ pending' = Append(pending, i)
    /\ offered' = [offered EXCEPT ![i] = pending']
    /\ ack' = IF BeforeAck THEN ack ELSE ack \cup {i}
    /\ UNCHANGED visible

Finish(i, success) ==
    /\ phase[i] = "writing" /\ output = i
    /\ phase' = [phase EXCEPT ![i] = "done"]
    /\ output' = 0 /\ queue' = 0
    /\ pending' = IF success \/ ~Rollback THEN pending ELSE visible
    /\ visible' = IF success THEN offered[i] ELSE visible
    /\ ack' = IF success THEN ack \cup {i} ELSE ack
    /\ UNCHANGED offered

Done == \A i \in Writers : phase[i] = "done"
Next == (\E i \in Writers : Edit(i) \/ Finish(i, TRUE) \/ Finish(i, FALSE))
        \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
BorrowedTextStable == \A i \in Writers : phase[i] = "writing" =>
                      output = i /\ pending = offered[i]
ReadersUnblocked == queue = 0
MatchesWhenIdle == output = 0 => pending = visible
ResponseAfterUpdate == \A i \in ack : \E k \in 1..Len(visible) : visible[k] = i
Settles == <>Done
=========================================================================

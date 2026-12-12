------------------------- MODULE ToolSteering -------------------------
EXTENDS Naturals, FiniteSets
CONSTANTS AfterBatch, ProtectHead, KeepFailures, Snapshot
VARIABLES phase, waiting, claimed, sent, restored, remaining, cut, held, late
vars == <<phase, waiting, claimed, sent, restored, remaining, cut, held, late>>
None == 0
Follow == 4
Init ==
    /\ phase = "tools" /\ waiting = {1, 2, Follow} /\ claimed = None
    /\ remaining \in {1, 2} /\ sent = {} /\ restored = {}
    /\ cut = FALSE /\ held \in BOOLEAN /\ late = FALSE

FinishTools ==
    /\ phase = "tools" /\ phase' = "ready"
    /\ UNCHANGED <<waiting, claimed, sent, restored, remaining, cut, held, late>>

\* Queue entry 3 arrives after the batch limit is known.
Enqueue ==
    /\ phase = "ready" /\ ~late /\ late' = TRUE /\ waiting' = waiting \cup {3}
    /\ UNCHANGED <<phase, claimed, sent, restored, remaining, cut, held>>

RestoreOrClear ==
    /\ phase # "done" /\ ~cut /\ cut' = TRUE
    /\ restored' = restored \cup waiting \cup
       (IF ProtectHead \/ claimed = None THEN {} ELSE {claimed})
    /\ waiting' = {} /\ held' = FALSE
    /\ UNCHANGED <<phase, claimed, sent, remaining, late>>

Eligible == waiting \ {Follow}
CanTake == (phase = "ready" \/ (~AfterBatch /\ phase = "tools")) /\
           claimed = None /\ ~held /\ remaining > 0 /\ Eligible # {} /\ (~cut \/ ~Snapshot)

Claim ==
    /\ CanTake /\ claimed' = CHOOSE n \in Eligible : \A other \in Eligible : n <= other
    /\ waiting' = waiting \ {claimed'} /\ remaining' = remaining - 1
    /\ UNCHANGED <<phase, sent, restored, cut, held, late>>

Store ==
    /\ claimed # None /\ sent' = sent \cup {claimed} /\ claimed' = None
    /\ UNCHANGED <<phase, waiting, restored, remaining, cut, held, late>>

Fail ==
    /\ claimed # None /\ phase' = "done" /\ held' = TRUE /\ claimed' = None
    /\ waiting' = IF KeepFailures THEN waiting \cup {claimed} ELSE waiting
    /\ UNCHANGED <<sent, restored, remaining, cut, late>>

Stop ==
    /\ phase = "ready" /\ claimed = None /\ phase' = "done"
    /\ UNCHANGED <<waiting, claimed, sent, restored, remaining, cut, held, late>>

Next == FinishTools \/ Enqueue \/ RestoreOrClear \/ Claim \/ Store \/ Fail \/ Stop
        \/ (phase = "done" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
OnlyAfterTools == phase = "tools" => claimed = None /\ sent = {}
SingleOwner == (sent \cap restored = {}) /\ (claimed = None \/ claimed \notin restored)
Separate == Follow \notin sent /\ 3 \notin sent /\ (2 \in sent => 1 \in sent)
Conservation ==
    waiting \cup restored \cup sent \cup (IF claimed = None THEN {} ELSE {claimed}) =
    {1, 2, Follow} \cup (IF late THEN {3} ELSE {})
Settles == <>(phase = "done")
=========================================================================

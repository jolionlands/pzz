------------------------ MODULE SessionExport ------------------------
EXTENDS Naturals
CONSTANTS FreshNames, PublishComplete, CleanupOwned
Writers == {"one", "two"}
VARIABLES phase, staged, neighbor, dest
vars == <<phase, staged, neighbor, dest>>

Init == /\ phase = [w \in Writers |-> "idle"]
        /\ staged = {}
        /\ neighbor = "untouched"
        /\ dest = "original"

\* The two writers target the same destination. A neighboring .tmp
\* belongs to the user throughout the run.
Create(w) ==
    /\ phase[w] = "idle"
    /\ phase' = [phase EXCEPT ![w] = "open"]
    /\ staged' = staged \cup {w}
    /\ neighbor' = IF FreshNames THEN neighbor ELSE "removed"
    /\ UNCHANGED dest

Finish(w) ==
    /\ phase[w] = "open"
    /\ phase' = [phase EXCEPT ![w] = "synced"]
    /\ UNCHANGED <<staged, neighbor, dest>>

Replace(w) ==
    /\ phase[w] = "synced" \/ (~PublishComplete /\ phase[w] = "open")
    /\ w \in staged
    /\ phase' = [phase EXCEPT ![w] = "done"]
    /\ dest' = IF phase[w] = "synced" THEN w ELSE "partial"
    /\ staged' = staged \ {w}
    /\ UNCHANGED neighbor

Failure(w) ==
    /\ phase[w] \in {"open", "synced"}
    /\ phase' = [phase EXCEPT ![w] = "failed"]
    /\ staged' = IF CleanupOwned THEN staged \ {w} ELSE {}
    /\ UNCHANGED <<neighbor, dest>>

Step(w) == Create(w) \/ Finish(w) \/ Replace(w) \/ Failure(w)
Done == \A w \in Writers : phase[w] \in {"done", "failed"}
Next == (\E w \in Writers : Step(w)) \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
LeaveNeighbor == neighbor = "untouched"
CompleteOnly == dest \in Writers \cup {"original"}
Independent == staged = {w \in Writers : phase[w] \in {"open", "synced"}}
Settled == <>Done
=====================================================================

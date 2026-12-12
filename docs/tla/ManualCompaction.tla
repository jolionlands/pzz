------------------- MODULE ManualCompaction -------------------
EXTENDS Naturals
CONSTANTS JoinOnFailure, RespectStop
VARIABLES worker, ui, stop, choice, result, saved, stoppedAtDecision
vars == <<worker, ui, stop, choice, result, saved, stoppedAtDecision>>

Init == /\ worker = "running" /\ ui = "active" /\ stop = FALSE
        /\ choice = "none" /\ result = "none" /\ saved = FALSE /\ stoppedAtDecision = FALSE

\* The UI may lose its input or output after the worker has already finished.
DrawError == /\ ui = "active" /\ worker # "joined"
             /\ ui' = IF JoinOnFailure THEN "recovering" ELSE "released"
             /\ stop' = TRUE
             /\ UNCHANGED <<worker, choice, result, saved, stoppedAtDecision>>

Escape == /\ ui = "active" /\ worker # "joined" /\ ~stop
          /\ stop' = TRUE /\ UNCHANGED <<worker, ui, choice, result, saved, stoppedAtDecision>>

\* The last cancellation check immediately precedes the atomic session save.
\* A stop after this decision cannot undo a committed summary.
Decide == /\ worker = "running" /\ worker' = "decided"
          /\ stoppedAtDecision' = stop
          /\ choice' \in (IF stop /\ RespectStop THEN {"canceled"} ELSE {"failure", "save"})
          /\ UNCHANGED <<ui, stop, result, saved>>

Finish == /\ worker = "decided" /\ worker' = "done"
          /\ saved' = (choice = "save")
          /\ result' = IF choice = "save" THEN "stats" ELSE "owned"
          /\ UNCHANGED <<ui, stop, choice, stoppedAtDecision>>

Join == /\ worker = "done" /\ ui # "released" /\ worker' = "joined"
        /\ UNCHANGED <<ui, stop, choice, result, saved, stoppedAtDecision>>

Release == /\ worker = "joined" /\ ui # "released" /\ ui' = "released"
           /\ result' = IF ui = "recovering" THEN "disposed" ELSE "delivered"
           /\ UNCHANGED <<worker, stop, choice, saved, stoppedAtDecision>>

Advance == Decide \/ Finish \/ Join \/ Release
Next == Advance \/ Escape \/ DrawError \/ (ui = "released" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Advance)

JoinedBeforeRelease == ui = "released" => worker = "joined"
NoOrphan == ui = "released" => result \in {"disposed", "delivered"}
NoCanceledSave == stoppedAtDecision => ~saved
Terminates == <>(ui = "released")
===============================================================

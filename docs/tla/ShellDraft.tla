--------------------------- MODULE ShellDraft ---------------------------
EXTENDS Naturals
CONSTANTS RejectQueue, RequireIdle, SeparateDraft, HoldOnStop
VARIABLES worker, draft, queued, sent, ran, overlap, restore
vars == <<worker, draft, queued, sent, ran, overlap, restore>>
Init == /\ worker = "active" /\ draft = "shell" /\ queued = "waiting"
        /\ sent = FALSE /\ ran = FALSE /\ overlap = FALSE /\ restore = FALSE

Queue == /\ draft = "shell" /\ ~RejectQueue
         /\ sent' = TRUE /\ draft' = "empty"
         /\ UNCHANGED <<worker, queued, ran, overlap, restore>>
Enter == /\ draft = "shell" /\ (worker = "idle" \/ ~RequireIdle)
         /\ overlap' = (worker # "idle") /\ ran' = TRUE /\ draft' = "empty"
         /\ UNCHANGED <<worker, queued, sent, restore>>
Stop == /\ worker = "active" /\ worker' = "stopping"
        /\ IF draft = "shell" /\ SeparateDraft
              THEN /\ UNCHANGED draft /\ queued' = IF HoldOnStop THEN "held" ELSE queued
              ELSE /\ draft' = IF draft = "shell" THEN "mixed" ELSE "ordinary"
                   /\ queued' = "empty"
        /\ UNCHANGED <<sent, ran, overlap, restore>>
Finish == /\ worker = "active" /\ worker' = "complete"
          /\ UNCHANGED <<draft, queued, sent, ran, overlap, restore>>
Join == /\ worker \in {"stopping", "complete"} /\ worker' = "idle"
        /\ queued' = IF queued = "waiting" THEN "delivered" ELSE queued
        /\ UNCHANGED <<draft, sent, ran, overlap, restore>>
Restore == /\ worker = "idle" /\ queued = "held" /\ draft = "empty"
           /\ queued' = "empty" /\ draft' = "ordinary" /\ restore' = TRUE
           /\ UNCHANGED <<worker, sent, ran, overlap>>
Next == Queue \/ Enter \/ Stop \/ Finish \/ Join \/ Restore
Spec == Init /\ [][Next]_vars /\ WF_vars(Join) /\ WF_vars(Restore)
NoLeak == ~sent /\ draft # "mixed"
SingleWriter == ~overlap
StopKeepsQueue == worker = "stopping" /\ draft = "shell" => queued = "held"
Recoverable == (worker = "idle" /\ draft = "empty" /\ queued = "held") ~> restore
=============================================================================

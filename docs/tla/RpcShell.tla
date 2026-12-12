----------------------------- MODULE RpcShell -----------------------------
EXTENDS Naturals
CONSTANTS IsolateAbort, JoinFirst, SaveFirst, DeferPrompt, MarkPrompt, DrainFirst
VARIABLES worker, aborted, modelAbort, result, saved, response, prompt, queued
vars == <<worker, aborted, modelAbort, result, saved, response, prompt, queued>>

Init == /\ worker = "running" /\ aborted = FALSE /\ modelAbort = FALSE
        /\ result = "none" /\ saved = "pending" /\ response = "pending"
        /\ prompt = "none" /\ queued = "none"
StopShell == /\ worker = "running" /\ ~aborted
             /\ aborted' = TRUE /\ UNCHANGED <<worker, modelAbort, result, saved, response, prompt, queued>>
StopModel == /\ worker = "running" /\ ~modelAbort
             /\ modelAbort' = TRUE /\ UNCHANGED <<worker, aborted, result, saved, response, prompt, queued>>
Receive == /\ prompt = "none" /\ response = "pending"
           /\ prompt' = IF ~MarkPrompt THEN "steering" ELSE IF DeferPrompt THEN "held" ELSE "started"
           /\ UNCHANGED <<worker, aborted, modelAbort, result, saved, response, queued>>
Complete == /\ worker = "running" /\ worker' = "done"
            /\ result' = IF aborted \/ (modelAbort /\ ~IsolateAbort) THEN "cancelled" ELSE "finished"
            /\ UNCHANGED <<aborted, modelAbort, saved, response, prompt, queued>>
Enqueue == /\ worker = "running" /\ queued = "none"
           /\ queued' \in {"bash", "abort"}
           /\ UNCHANGED <<worker, aborted, modelAbort, result, saved, response, prompt>>
Drain == /\ queued \in {"bash", "abort"}
         /\ queued' = CASE worker # "joined" -> "handled"
                        [] queued = "bash" -> "escaped"
                        [] prompt = "started" -> "interrupted"
                        [] OTHER -> "handled"
         /\ UNCHANGED <<worker, aborted, modelAbort, result, saved, response, prompt>>
Join == /\ worker = "done" /\ worker' = "joined"
        /\ (~DrainFirst \/ queued \notin {"bash", "abort"})
        /\ UNCHANGED <<result, aborted, modelAbort, saved, response, prompt, queued>>
Save == /\ (worker = "joined" \/ (~JoinFirst /\ worker = "done"))
        /\ saved = "pending" /\ saved' \in {"ok", "failed"}
        /\ UNCHANGED <<worker, aborted, modelAbort, result, response, prompt, queued>>
Reply == /\ worker = "joined" /\ (saved # "pending" \/ ~SaveFirst)
         /\ response = "pending" /\ response' = IF saved = "failed" THEN "error" ELSE "ok"
         /\ UNCHANGED <<worker, aborted, modelAbort, result, saved, prompt, queued>>
Dispatch == /\ prompt = "held" /\ response # "pending" /\ prompt' = "started"
            /\ UNCHANGED <<worker, aborted, modelAbort, result, saved, response, queued>>
Next == Enqueue \/ Drain \/ StopShell \/ StopModel \/ Receive \/ Complete \/ Join \/ Save \/ Reply \/ Dispatch
Spec == Init /\ [][Next]_vars /\ WF_vars(Drain) /\ WF_vars(Complete) /\ WF_vars(Join)
             /\ WF_vars(Save) /\ WF_vars(Reply) /\ WF_vars(Dispatch)
NoCrossAbort == result = "cancelled" => aborted
NoEarlySave == saved # "pending" => worker = "joined"
NoFalseSuccess == response = "ok" => saved = "ok"
NoOverlap == prompt = "started" => response # "pending"
NoSteering == prompt # "steering"
NoStaleBash == queued # "escaped"
NoStaleAbort == queued # "interrupted"
Responds == <> (response # "pending")
StartsHeld == (prompt = "held") ~> (prompt = "started")
=============================================================================

------------------------- MODULE RpcHandoff -------------------------
EXTENDS Naturals
CONSTANTS CloseBeforeEnd, GatePop, JoinBeforeStart
VARIABLES worker, reading, prompt, dispatcher

vars == <<worker, reading, prompt, dispatcher>>
Init == /\ worker = "running" /\ reading = TRUE
        /\ prompt = "absent" /\ dispatcher = "active"
Announce == /\ worker = "running"
            /\ worker' = "announced" /\ reading' = ~CloseBeforeEnd
            /\ UNCHANGED <<prompt, dispatcher>>
Receive == /\ worker # "running" /\ prompt = "absent"
           /\ prompt' = IF reading THEN "busy" ELSE "ready"
           /\ UNCHANGED <<worker, reading, dispatcher>>
Pop == /\ dispatcher = "active" /\ prompt # "absent"
       /\ worker # "finished" /\ (~GatePop \/ reading)
       /\ dispatcher' = "premature"
       /\ UNCHANGED <<worker, reading, prompt>>
Wake == /\ dispatcher = "active" /\ ~reading
        /\ dispatcher' = "joining" /\ UNCHANGED <<worker, reading, prompt>>
Finish == /\ worker = "announced" /\ worker' = "finished" /\ reading' = FALSE
          /\ UNCHANGED <<prompt, dispatcher>>
Join == /\ dispatcher = "joining" /\ (~JoinBeforeStart \/ worker = "finished")
        /\ dispatcher' = "idle" /\ UNCHANGED <<worker, reading, prompt>>
Accept == /\ dispatcher = "idle" /\ prompt # "absent"
          /\ dispatcher' = "accepted" /\ UNCHANGED <<worker, reading, prompt>>
Done == /\ dispatcher \in {"accepted", "premature"} /\ UNCHANGED vars
Next == Announce \/ Receive \/ Pop \/ Wake \/ Finish \/ Join \/ Accept \/ Done
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
FreshPrompt == prompt # "busy"
WaitForHandoff == dispatcher # "premature"
NoOverlap == dispatcher \in {"idle", "accepted"} => worker = "finished"
Delivered == <>(dispatcher = "accepted")
=====================================================================

---------------------- MODULE ProviderDeadline ----------------------
EXTENDS Naturals
CONSTANT ClearLocal
VARIABLES gen, phase, socket, watch, expired, cancel, accepted, stale
vars == <<gen, phase, socket, watch, expired, cancel, accepted, stale>>

Init == /\ gen = 1 /\ phase = "start" /\ socket = 0 /\ watch = "waiting"
        /\ expired = FALSE /\ cancel = FALSE /\ accepted = FALSE /\ stale = FALSE

Publish == /\ phase = "start" /\ ~expired /\ ~cancel
           /\ phase' = "read" /\ socket' = gen
           /\ UNCHANGED <<gen, watch, expired, cancel, accepted, stale>>

\* The read-side clock check under the mutex also catches a delayed watcher.
FinishRead == /\ phase = "read" /\ phase' = "returned"
              /\ expired' \in {expired, TRUE}
              /\ UNCHANGED <<gen, socket, watch, cancel, accepted, stale>>

UserCancel == /\ phase \in {"start", "read", "returned"} /\ ~cancel
              /\ cancel' = TRUE
              /\ UNCHANGED <<gen, phase, socket, watch, expired, accepted, stale>>

\* Total expiry can occur even before a socket has been published.
Fire == /\ watch = "waiting" /\ phase \in {"start", "read", "returned"}
        /\ ~expired /\ watch' = "interrupt" /\ expired' = TRUE
        /\ UNCHANGED <<gen, phase, socket, cancel, accepted, stale>>

Abort == /\ watch = "interrupt" /\ watch' = "stopped"
         /\ stale' = (stale \/ (socket # 0 /\ socket # gen))
         /\ UNCHANGED <<gen, phase, socket, expired, cancel, accepted>>

Decide == /\ phase \in {"start", "read", "returned"}
          /\ (phase = "returned" \/ expired \/ cancel)
          /\ accepted' = (~expired /\ ~cancel /\ phase = "returned")
          /\ phase' = "joining"
          /\ watch' = IF watch = "waiting" THEN "stopped" ELSE watch
          /\ UNCHANGED <<gen, socket, expired, cancel, stale>>

Join == /\ phase = "joining" /\ watch = "stopped"
        /\ phase' = "retired" /\ socket' = IF ClearLocal THEN 0 ELSE socket
        /\ UNCHANGED <<gen, watch, expired, cancel, accepted, stale>>

NextRequest == /\ gen < 2 /\ phase = "retired"
               /\ gen' = gen + 1 /\ phase' = "start" /\ watch' = "waiting"
               /\ expired' = FALSE /\ cancel' = FALSE /\ accepted' = FALSE
               /\ UNCHANGED <<socket, stale>>

Done == phase = "retired" /\ gen = 2
Step == Publish \/ FinishRead \/ UserCancel \/ Fire \/ Abort \/ Decide \/ Join \/ NextRequest
Next == Step \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Step)
NoOldSocket == ~stale
NoLateReply == accepted => (~expired /\ ~cancel)
JoinedBeforeReuse == phase = "retired" => watch = "stopped"
Terminates == <>Done
=====================================================================

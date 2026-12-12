------------------------- MODULE RetryWait -------------------------
EXTENDS Naturals
CONSTANTS OnlyWaiting, DisarmOnError, HonorCancellation
VARIABLES phase, gate, asked, result, turn

vars == <<phase, gate, asked, result, turn>>

Init == /\ phase = "provider" /\ gate = "idle"
        /\ asked = FALSE /\ result = "pending" /\ turn = 1

\* Arm before the retry-start event is visible to the input thread.
Arm == /\ phase = "provider"
       /\ phase' = "publishing" /\ gate' = "waiting"
       /\ UNCHANGED <<asked, result, turn>>

Published == /\ phase = "publishing"
             /\ phase' = "sleeping"
             /\ UNCHANGED <<gate, asked, result, turn>>

\* A failed output or missing sleeper leaves no future wait to cancel.
Failure == /\ phase = "publishing"
           /\ phase' = "ended" /\ result' = "failed"
           /\ gate' = IF DisarmOnError THEN "idle" ELSE gate
           /\ UNCHANGED <<asked, turn>>

\* A request races with the end of the delay. Only a waiting gate may
\* change. No cancellation is stored on the turn's general stop signal.
AbortRetry == /\ gate = "waiting" \/ (~OnlyWaiting /\ gate = "idle")
              /\ gate' = "canceled" /\ asked' = TRUE
              /\ UNCHANGED <<phase, result, turn>>

Finish == /\ phase = "sleeping"
          /\ phase' = "ended" /\ gate' = "idle"
          /\ result' = IF HonorCancellation /\ gate = "canceled"
                        THEN "stopped" ELSE "next"
          /\ UNCHANGED <<asked, turn>>

NextTurn == /\ phase = "ended" /\ turn = 1
            /\ phase' = "provider" /\ turn' = 2
            /\ asked' = FALSE /\ result' = "pending"
            /\ UNCHANGED gate

Done == /\ phase = "ended" /\ turn = 2 /\ UNCHANGED vars
Progress == Arm \/ Published \/ Failure \/ Finish \/ NextTurn \/ Done
Next == AbortRetry \/ Progress
Spec == Init /\ [][Next]_vars /\ WF_vars(Progress)
IdleOutsideWait == phase \in {"provider", "ended"} => gate = "idle"
NoLostAbort == result = "next" => ~asked
NoFalseAbort == result = "stopped" => asked
Terminates == <>(phase = "ended" /\ turn = 2)
====================================================================

------------------------- MODULE TerminalHangup -------------------------
EXTENDS Naturals
CONSTANTS Recognize, Drain, Prioritize, Cancel, Join, Retire
VARIABLES phase, mode, ready, wake, input, buffered, delivered, stopped, joined
vars == <<phase, mode, ready, wake, input, buffered, delivered, stopped, joined>>

Init ==
    /\ phase = "poll" /\ mode \in {"idle", "live", "foreground"}
    /\ ready = FALSE /\ wake \in {"quiet", "hot", "closed"}
    /\ input \in 0..2 /\ buffered = input /\ delivered = 0
    /\ stopped = FALSE /\ joined = FALSE

Disconnect == /\ ~ready /\ ready' = TRUE
              /\ UNCHANGED <<phase,mode,wake,input,buffered,delivered,stopped,joined>>

Poll ==
    /\ phase = "poll"
    /\ IF ready /\ Recognize /\ (Prioritize \/ wake # "hot")
       THEN IF Drain /\ buffered > 0 /\ mode # "foreground"
            THEN /\ buffered' = buffered - 1 /\ delivered' = delivered + 1
                 /\ UNCHANGED <<phase,wake>>
            ELSE /\ phase' = "stop" /\ UNCHANGED <<wake,buffered,delivered>>
       ELSE /\ wake' = IF Retire /\ wake = "closed" THEN "quiet" ELSE wake
            /\ UNCHANGED <<phase,buffered,delivered>>
    /\ UNCHANGED <<mode,ready,input,stopped,joined>>

Stop ==
    /\ phase = "stop" /\ stopped' = (Cancel \/ mode = "idle")
    /\ phase' = "join"
    /\ UNCHANGED <<mode,ready,wake,input,buffered,delivered,joined>>
Finish ==
    /\ phase = "join" /\ joined' = (Join \/ mode = "idle")
    /\ phase' = "done"
    /\ UNCHANGED <<mode,ready,wake,input,buffered,delivered,stopped>>

Next == Disconnect \/ Poll \/ Stop \/ Finish
Spec == Init /\ [][Next]_vars /\ WF_vars(Poll) /\ WF_vars(Stop) /\ WF_vars(Finish)
DrainBeforeStop == phase # "poll" => (IF mode = "foreground" THEN delivered = 0 ELSE delivered = input)
SafeJoin == phase \in {"join","done"} => stopped
Quiescent == phase = "done" => ready /\ joined
Leaves == ready ~> (phase = "done")
NoSpin == (wake = "closed") ~> (wake = "quiet" \/ ready)
==========================================================================

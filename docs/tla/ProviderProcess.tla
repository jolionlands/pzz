------------------------ MODULE ProviderProcess ------------------------
EXTENDS Naturals
CONSTANTS GuardReap, JoinCallback, RecheckCancel, RetireFirst
VARIABLES phase, cancel, callback, live, stale, kind, outcome

vars == <<phase, cancel, callback, live, stale, kind, outcome>>

\* One process from spawn to release. POSIX pins the numeric group until
\* waitpid consumes the leader. A Windows job handle lives until release.
Init == /\ phase = "spawned" /\ cancel = FALSE /\ callback = "idle"
        /\ outcome = "pending" /\ live = TRUE /\ stale = FALSE /\ kind \in {"group", "job"}

Publish == /\ phase = "spawned" /\ phase' = "armed"
           /\ UNCHANGED <<cancel, callback, live, stale, kind, outcome>>

\* The first poll after publication also sees a cancellation that happened
\* before there was any callback to invoke.
Start == /\ phase = "armed"
         /\ phase' = IF cancel /\ RecheckCancel THEN "closing" ELSE "io"
         /\ UNCHANGED <<cancel, callback, live, stale, kind, outcome>>

Stop == /\ ~cancel /\ phase # "released" /\ cancel' = TRUE
        /\ callback' = IF phase \in {"armed", "io", "closing"}
                         THEN "entered" ELSE "idle"
        /\ UNCHANGED <<phase, live, stale, kind, outcome>>

Pin == /\ callback = "entered"
       /\ callback' = IF live \/ kind = "job" THEN "pinned" ELSE "returned"
       /\ UNCHANGED <<phase, cancel, live, stale, kind, outcome>>

Signal == /\ callback = "pinned" /\ callback' = "returned"
          /\ stale' = (kind = "group" /\ ~live)
          /\ UNCHANGED <<phase, cancel, live, kind, outcome>>

\* The worker may see EOF, cancellation or a launch failure. It owns all
\* pipe handles. Signaling never consumes the child's wait status.
Close == /\ phase \in {"io", "armed"} /\ phase' = "closing"
         /\ UNCHANGED <<cancel, callback, live, stale, kind, outcome>>

Reap == /\ phase = "closing" /\ live
        /\ (GuardReap /\ kind = "group" => callback # "pinned")
        /\ live' = FALSE
        /\ UNCHANGED <<phase, cancel, callback, stale, kind, outcome>>

Classification == IF cancel THEN "canceled" ELSE "retryable"

\* A broken pipe must be classified only after the slot has joined its
\* last callback. The negative control classifies while it is still armed.
EarlyCheck == /\ ~RetireFirst /\ phase = "closing" /\ outcome = "pending"
              /\ outcome' = Classification
              /\ UNCHANGED <<phase, cancel, callback, live, stale, kind>>

Retire == /\ phase = "closing" /\ ~live
          /\ (JoinCallback => callback \in {"idle", "returned"})
          /\ (RetireFirst \/ outcome # "pending")
          /\ phase' = "released"
          /\ outcome' = IF RetireFirst THEN Classification ELSE outcome
          /\ UNCHANGED <<cancel, callback, live, stale, kind>>

Next == Publish \/ Start \/ Stop \/ Pin \/ Signal \/ Close \/ Reap \/ EarlyCheck \/ Retire
        \/ (phase = "released" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Publish) /\ WF_vars(Start)
        /\ WF_vars(Pin) /\ WF_vars(Signal) /\ WF_vars(Close)
        /\ WF_vars(Reap) /\ WF_vars(EarlyCheck) /\ WF_vars(Retire)

NoReusedGroup == ~stale
NoDetachedCallback == phase = "released" => callback \in {"idle", "returned"} /\ ~live
NoMissedCancel == phase = "io" /\ cancel => callback # "idle"
NoFalseRetry == phase = "released" /\ cancel => outcome = "canceled"
Retired == <>(phase = "released")
========================================================================

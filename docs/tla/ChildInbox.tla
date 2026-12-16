--------------------------- MODULE ChildInbox ---------------------------
EXTENDS Naturals, Sequences, FiniteSets

\* Two back-to-back requests and two steers per request. The watcher may
\* read a later request before the consumer has finished the first one.
Runs == {1, 2}
Steers == {3, 4, 5, 6}
Frames == Runs \cup Steers
\* One slot per arena. The production count and byte ceilings share
\* one admission gate. A borrowed steer no longer occupies a slot.
Capacity == 3
Owner(f) == IF f \in Runs THEN f ELSE IF f <= 4 THEN 1 ELSE 2

VARIABLES received, pending, closed, held, claimed, released, sealed, finished
VARIABLES canceled, overloaded, rejected, signaled
vars == <<received, pending, closed, held, claimed, released, sealed, finished,
          canceled, overloaded, rejected, signaled>>
Queued == {pending[i] : i \in 1..Len(pending)}
Refused == canceled \cup overloaded \cup rejected \cup sealed \cup finished

Init ==
    /\ received = {} /\ pending = <<>> /\ closed = FALSE /\ held = {}
    /\ canceled = {} /\ overloaded = {} /\ rejected = {} /\ signaled = {}
    /\ claimed = {} /\ released = {} /\ finished = {} /\ sealed = {}

\* Each decoded frame owns its backing storage. A late steer for an
\* already retired request is released by the watcher.
Receive(f) ==
    /\ ~closed /\ f \in Frames \ received
    /\ IF f \in Runs THEN f = 1 \/ 1 \in received ELSE Owner(f) \in received
    /\ received' = received \cup {f}
    /\ LET full == Len(pending) = Capacity
           drop == Owner(f) \in Refused
       IN /\ IF drop \/ full
             THEN /\ released' = released \cup {f} /\ UNCHANGED pending
             ELSE /\ pending' = Append(pending, f) /\ UNCHANGED released
          /\ overloaded' = IF full /\ ~drop /\ f \in Steers
                           THEN overloaded \cup {Owner(f)} ELSE overloaded
          /\ rejected' = IF full /\ f \in Runs THEN rejected \cup {f} ELSE rejected
    /\ UNCHANGED <<closed, held, claimed, sealed, finished, canceled, signaled>>

\* One signal per ID (duplicates are idempotent). A queued cancel
\* stays with that request until its turn. A stale signal is ignored.
Cancel(r) ==
    /\ ~closed /\ r \in (Runs \cap received) \ signaled
    /\ signaled' = signaled \cup {r}
    /\ canceled' = IF r \in Queued THEN canceled \cup {r} ELSE canceled
    /\ UNCHANGED <<received, pending, closed, held, claimed, released,
                   sealed, finished, overloaded, rejected>>

\* The consumer borrows the first run and owns at most one steer.
Take ==
    /\ Len(pending) > 0 /\ held = {} /\ Head(pending) \notin Refused
    /\ LET run == Head(pending)
           ready == SelectSeq(pending, LAMBDA f : f \in Steers /\ Owner(f) = run)
       IN /\ Len(ready) > 0
          /\ held' = {Head(ready)}
          /\ pending' = SelectSeq(pending, LAMBDA f : f # Head(ready))
          /\ claimed' = claimed \cup {<<run, Head(ready), run \in Refused>>}
    /\ UNCHANGED <<canceled, overloaded, rejected, signaled>>
    /\ UNCHANGED <<received, closed, released, sealed, finished>>

Return ==
    /\ held # {} /\ released' = released \cup held /\ held' = {}
    /\ UNCHANGED <<canceled, overloaded, rejected, signaled>>
    /\ UNCHANGED <<received, pending, closed, claimed, sealed, finished>>

\* Success and failures share the same retirement action. A failed run
\* can have steers that were never consumed.
Finish ==
    /\ Len(pending) > 0 /\ held = {}
    /\ LET run == Head(pending)
       IN /\ finished' = finished \cup {run}
          /\ pending' = SelectSeq(pending, LAMBDA f : Owner(f) # run)
          /\ released' = released \cup {f \in Queued : Owner(f) = run}
    /\ UNCHANGED <<canceled, overloaded, rejected, signaled>>
    /\ UNCHANGED <<received, closed, held, claimed, sealed>>

\* takeSteer closes admission under the same lock as its empty check.
Seal ==
    /\ Len(pending) > 0 /\ held = {} /\ Head(pending) \notin Refused
    /\ Head(pending) \notin sealed
    /\ ~(\E f \in Queued \cap Steers : Owner(f) = Head(pending))
    /\ sealed' = sealed \cup {Head(pending)}
    /\ UNCHANGED <<canceled, overloaded, rejected, signaled>>
    /\ UNCHANGED <<received, pending, closed, held, claimed, released, finished>>

Close ==
    /\ ~closed /\ closed' = TRUE
    /\ UNCHANGED <<canceled, overloaded, rejected, signaled>>
    /\ UNCHANGED <<received, pending, held, claimed, released, sealed, finished>>

Done == closed /\ Len(pending) = 0 /\ held = {}
Next == (\E f \in Frames : Receive(f)) \/ (\E r \in Runs : Cancel(r)) \/ Take \/ Return \/ Seal \/ Finish \/ Close
        \/ (Done /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
SingleOwner ==
    /\ received = Queued \cup released \cup held
    /\ Cardinality(received) = Len(pending) + Cardinality(released) + Cardinality(held)
Isolated == \A c \in claimed : c[1] = Owner(c[2])
Retired == \A f \in received : Owner(f) \in finished => f \in released
Cutoff == \A f \in (Queued \cup held) \cap Steers : Owner(f) \notin sealed
Bounded == Len(pending) <= Capacity
NoLateSteer == \A c \in claimed : ~c[3]
Cancellation ==
    /\ canceled \subseteq signaled
    /\ canceled \subseteq ((Runs \cap Queued) \cup finished)
    /\ rejected \cap (Queued \cup finished) = {}
    /\ rejected \subseteq released
Drained == <>(Done /\ released = received)
=============================================================================

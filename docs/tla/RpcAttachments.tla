------------------------ MODULE RpcAttachments ------------------------
EXTENDS Naturals, Sequences
CONSTANTS PairColumns, CopyBatch, ProtectClaim, CopyRetry, TextOnly
VARIABLES queued, images, claim, batch, parts, cleared, echo, stage
vars == <<queued, images, claim, batch, parts, cleared, echo, stage>>

\* One text-only message between two messages with attachments.
Parts(id) == CASE id = 1 -> <<11>> [] id = 2 -> <<>> [] OTHER -> <<31,32>>
Groups(ids) == [k \in 1..Len(ids) |-> Parts(ids[k])]
Prefix(xs, n) == SubSeq(xs, 1, n)
Drop(xs, n) == SubSeq(xs, n + 1, Len(xs))

Init ==
    /\ queued = <<1,2,3>> /\ images = Groups(queued)
    /\ claim = 0 /\ batch = <<>> /\ parts = <<>>
    /\ cleared = FALSE /\ echo = <<>> /\ stage = "ready"

\* A tool steering callback borrows the first pair while the lock is free.
Claim ==
    /\ stage = "ready" /\ Len(queued) > 0
    /\ claim' = Head(queued) /\ stage' = "claimed"
    /\ UNCHANGED <<queued, images, batch, parts, cleared, echo>>

FinishClaim ==
    /\ stage = "claimed" /\ Len(queued) > 0
    /\ \E n \in {0,1} :
        /\ queued' = Drop(queued, n)
        /\ images' = IF PairColumns THEN Drop(images, n) ELSE images
        /\ stage' = IF n = 1 THEN "ready" ELSE "done"
    /\ claim' = 0
    /\ UNCHANGED <<batch, parts, cleared, echo>>

\* clear_queue can race the borrow. It exposes text and frees all other parts.
Clear ==
    /\ ~cleared /\ stage # "done" /\ cleared' = TRUE
    /\ LET n == IF ProtectClaim /\ claim # 0 THEN 1 ELSE 0 IN
        /\ queued' = Prefix(queued, n) /\ images' = Prefix(images, n)
        /\ echo' = IF TextOnly THEN <<>> ELSE Drop(images, n)
    /\ UNCHANGED <<claim, batch, parts, stage>>

\* A worker owns its copy after the queue consumes the accepted prefix.
Start ==
    /\ stage = "ready" /\ Len(queued) > 0
    /\ \E n \in {1, Len(queued)} :
        /\ batch' = Prefix(queued, n)
        /\ parts' = IF CopyBatch THEN Prefix(images, n) ELSE <<>>
        /\ queued' = Drop(queued, n) /\ images' = Drop(images, n)
    /\ stage' = "running"
    /\ UNCHANGED <<claim, cleared, echo>>

Retry ==
    /\ stage = "running" /\ stage' = "retry"
    /\ parts' = IF CopyRetry THEN parts ELSE <<>>
    /\ UNCHANGED <<queued, images, claim, batch, cleared, echo>>

Stop ==
    /\ stage \in {"ready", "running", "retry"}
    /\ stage' = "done"
    /\ UNCHANGED <<queued, images, claim, batch, parts, cleared, echo>>

Next == Claim \/ FinishClaim \/ Clear \/ Start \/ Retry \/ Stop
        \/ (stage = "done" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Paired == images = Groups(queued)
BorrowLive == claim # 0 => IF Len(queued) = 0 THEN FALSE ELSE Head(queued) = claim
BatchOwned == parts = Groups(batch)
NoAttachmentEcho == echo = <<>>
Settles == <>(stage = "done")
=========================================================================

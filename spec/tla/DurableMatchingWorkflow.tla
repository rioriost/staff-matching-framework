---------------------- MODULE DurableMatchingWorkflow -----------------------
EXTENDS Integers

VARIABLES
    \* @type: Int;
    revision,
    \* @type: {phase: Str, source: Int, publishedAt: Int, schemaOk: Bool, contentOk: Bool, confidenceOk: Bool};
    artifact

vars == <<revision, artifact>>
Revisions == 1..3
Terminal == {"rejected", "published"}
Phases == {"idle", "staged", "approved"} \union Terminal

Init ==
    /\ revision = 1
    /\ artifact = [phase |-> "idle", source |-> 0, publishedAt |-> 0,
                   schemaOk |-> FALSE, contentOk |-> FALSE, confidenceOk |-> FALSE]

MeetsChecks == artifact.schemaOk /\ artifact.contentOk /\ artifact.confidenceOk
Current == artifact.source = revision

CanStage == artifact.phase = "idle" \/ (artifact.phase \in Terminal /\ ~Current)
CanApprove == artifact.phase = "staged" /\ Current /\ MeetsChecks
CanReject ==
    \/ (artifact.phase = "staged" /\ (~Current \/ ~MeetsChecks))
    \/ (artifact.phase = "approved" /\ ~Current)
CanPublish == artifact.phase = "approved" /\ Current
CanRevise == revision + 1 \in Revisions
CanWait == artifact.phase \in Terminal /\ Current

Stage ==
    /\ CanStage
    /\ \E schema, content, confidence \in BOOLEAN:
          artifact' = [phase |-> "staged", source |-> revision, publishedAt |-> 0,
                       schemaOk |-> schema, contentOk |-> content, confidenceOk |-> confidence]
    /\ UNCHANGED revision

Approve ==
    /\ CanApprove
    /\ artifact' = [artifact EXCEPT !.phase = "approved"]
    /\ UNCHANGED revision

Reject ==
    /\ CanReject
    /\ artifact' = [artifact EXCEPT !.phase = "rejected"]
    /\ UNCHANGED revision

Publish ==
    /\ CanPublish
    /\ artifact' = [artifact EXCEPT !.phase = "published", !.publishedAt = revision]
    /\ UNCHANGED revision

Revise ==
    /\ CanRevise
    /\ revision' = revision + 1
    /\ UNCHANGED artifact

\* A completed current revision can remain idle until the source changes.
WaitForRevision ==
    /\ CanWait
    /\ UNCHANGED vars

Next == Stage \/ Approve \/ Reject \/ Publish \/ Revise \/ WaitForRevision

TypeOK ==
    /\ revision \in Revisions
    /\ artifact \in [phase: Phases, source: {0} \union Revisions,
                    publishedAt: {0} \union Revisions,
                    schemaOk: BOOLEAN, contentOk: BOOLEAN, confidenceOk: BOOLEAN]
    /\ artifact.source <= revision
    /\ (artifact.source = 0) = (artifact.phase = "idle")

PublicationSafe ==
    /\ artifact.phase \in {"approved", "published"} => MeetsChecks
    /\ IF artifact.phase = "published"
       THEN artifact.publishedAt = artifact.source
       ELSE artifact.publishedAt = 0

Visible == artifact.phase = "published" /\ artifact.publishedAt = revision

VisibleIsCurrent == Visible => Current

\* Check that each reachable state has an enabled action, not just some state at a given depth.
HasNext == CanStage \/ CanApprove \/ CanReject \/ CanPublish \/ CanRevise \/ CanWait

=============================================================================

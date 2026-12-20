import { causalCaseIds, causalReference } from "./causal-retention-fixture.mjs";

// Synthetic verifier input for tests only; this is not native Fabric or Copilot evidence.
export function causalRunFixture({ candidateRevision, workspaceId, lakehouseId, semanticModelId, dataAgentId, observedAtMs }) {
  return {
    schemaVersion: 1, candidateRevision, workspaceId, lakehouseId, semanticModelId, dataAgentId,
    cases: causalCaseIds.map((caseId, index) => ({
      caseId, requestId: `causal-${index}`, observedAtMs, ...causalReference(caseId),
    })),
  };
}

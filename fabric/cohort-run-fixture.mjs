import { releaseCohortCases } from "./verify-cohort-run.mjs";

// Synthetic verifier input for tests only; this is not native Fabric or Copilot evidence.
export function cohortRunFixture({ candidateRevision, workspaceId, lakehouseId, observedAtMs }) {
  return {
    schemaVersion: 1, candidateRevision, workspaceId, lakehouseId,
    semanticModelId: "00000000-0000-0000-0000-000000000033",
    dataAgentId: "00000000-0000-0000-0000-000000000044",
    cases: releaseCohortCases.map(({ id, dax, copilot, values }, index) => ({
      caseId: id,
      dax: { requestId: `dax-${index}`, observedAtMs, status: dax, values: values ? [...values] : null },
      copilot: { requestId: `copilot-${index}`, observedAtMs, status: copilot,
        values: values ? values.map((value) => Math.round(value * 100) / 100) : null },
    })),
  };
}

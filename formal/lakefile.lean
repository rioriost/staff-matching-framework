import Lake
open Lake DSL

package «staff-matching-spec» where
  version := v!"1.0.0"
  leanOptions := #[⟨`warningAsError, true⟩]

lean_lib «StaffMatchingSpec» where
  roots := #[`StaffMatchingSpec]

lean_lib «ProofOracles» where
  roots := #[`PiiAuthorizationOracle, `FeedbackNoteOracle, `WasmAdmissionOracle, `GovernanceTagOracle,
    `AnalyticsCohortOracle, `AuditChainOracle, `MatchingFeatureScoreOracle, `StampGenerationOracle,
    `AllocationCertificateOracle, `RecoveryReconciliationOracle, `ReleaseAdmissionOracle, `SolverBenchmarkPolicyOracle,
    `MutationGateOracle]

@[default_target]
lean_exe «oracle-gen» where
  root := `OracleGen
  -- Lean 4.15's bundled Mach-O linker omits a flag required by newer dyld.
  moreLinkArgs := if System.Platform.isOSX then #["-Wl,-no_data_const"] else #[]

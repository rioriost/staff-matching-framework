import Lake
open Lake DSL

package «staff-matching-spec» where
  version := v!"1.0.0"

lean_lib «StaffMatchingSpec» where
  roots := #[`StaffMatchingSpec]

@[default_target]
lean_exe «oracle-gen» where
  root := `OracleGen

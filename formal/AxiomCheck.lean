import Lean
import StaffMatchingSpec

open Lean Elab Command

run_cmd do
  let allowed := [`propext, `Quot.sound, `Classical.choice]
  let env ← getEnv
  for (name, entry) in env.constants.toList do
    if let some idx := env.getModuleIdxFor? name then
      let moduleName := env.allImportedModuleNames[idx.toNat]!
      unless (`StaffMatchingSpec).isPrefixOf moduleName do continue
      match entry with
      | .axiomInfo info =>
        -- Unsafe compiler stubs cannot be used by a kernel-checked proof.
        unless info.isUnsafe do throwError m!"Unexpected axiom: {name}"
      | .thmInfo _ =>
        for axiomName in ← Lean.collectAxioms name do
          unless allowed.contains axiomName do
            throwError m!"{name} depends on an unapproved axiom: {axiomName}"
        if name.getPrefix == `StaffMatchingSpec then
          liftIO (IO.println s!"THEOREM {moduleName} {name.getString!}")
      | _ => pure ()
